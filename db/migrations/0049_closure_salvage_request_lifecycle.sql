-- =========================================================
-- 1. SUPPORT REJECTED STATUS IN STATUS HISTORY
-- =========================================================

ALTER TABLE transfer_request_status_history
    DROP CONSTRAINT IF EXISTS
        chk_transfer_request_status_history_new_status;

ALTER TABLE transfer_request_status_history
    ADD CONSTRAINT chk_transfer_request_status_history_new_status
    CHECK (
        new_status IN (
            'draft',
            'pending',
            'approved',
            'in_progress',
            'fulfilled',
            'partially_fulfilled',
            'cancelled',
            'rejected'
        )
    );

ALTER TABLE transfer_request_status_history
    DROP CONSTRAINT IF EXISTS
        chk_transfer_request_status_history_old_status;

ALTER TABLE transfer_request_status_history
    ADD CONSTRAINT chk_transfer_request_status_history_old_status
    CHECK (
        old_status IS NULL
        OR old_status IN (
            'draft',
            'pending',
            'approved',
            'in_progress',
            'fulfilled',
            'partially_fulfilled',
            'cancelled',
            'rejected'
        )
    );


-- =========================================================
-- 2. VALIDATE TRANSFER REQUEST STATUS TRANSITIONS
-- =========================================================

CREATE OR REPLACE FUNCTION validate_transfer_request_status_transition()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
        RETURN NEW;
    END IF;

    IF OLD.status IN (
        'fulfilled',
        'partially_fulfilled',
        'cancelled',
        'rejected'
    ) THEN
        RAISE EXCEPTION
            'TRANSFER_REQUEST_TERMINAL_STATUS';
    END IF;

    IF OLD.status = 'draft'
       AND NEW.status NOT IN (
           'pending',
           'cancelled'
       ) THEN
        RAISE EXCEPTION
            'INVALID_TRANSFER_REQUEST_STATUS_TRANSITION';
    END IF;

    IF OLD.status = 'pending'
       AND NEW.status NOT IN (
           'approved',
           'draft',
           'cancelled',
           'rejected'
       ) THEN
        RAISE EXCEPTION
            'INVALID_TRANSFER_REQUEST_STATUS_TRANSITION';
    END IF;

    IF OLD.status = 'approved'
       AND NEW.status NOT IN (
           'in_progress',
           'fulfilled',
           'partially_fulfilled',
           'cancelled'
       ) THEN
        RAISE EXCEPTION
            'INVALID_TRANSFER_REQUEST_STATUS_TRANSITION';
    END IF;

    IF OLD.status = 'in_progress'
       AND NEW.status NOT IN (
           'approved',
           'fulfilled',
           'partially_fulfilled',
           'cancelled'
       ) THEN
        RAISE EXCEPTION
            'INVALID_TRANSFER_REQUEST_STATUS_TRANSITION';
    END IF;

    RETURN NEW;
END;
$$;


-- =========================================================
-- 3. CLOSURE SALVAGE REQUEST LIFECYCLE VIEW
-- =========================================================

CREATE OR REPLACE VIEW v_closure_salvage_request_lifecycle AS
SELECT
    tr.id AS transfer_request_id,
    tr.request_number,
    tr.status,
    tr.priority,

    tr.storage_point_closure_id,
    tr.destination_storage_point_id,

    tr.created_by,
    tr.submitted_at,
    tr.approved_at,
    tr.completed_at,
    tr.cancelled_at,

    COALESCE(item_totals.item_count, 0)
        AS item_count,

    COALESCE(item_totals.requested_quantity, 0)
        AS requested_quantity,

    COALESCE(item_totals.cancelled_quantity, 0)
        AS cancelled_quantity,

    COALESCE(item_totals.received_quantity, 0)
        AS received_quantity,

    COALESCE(item_totals.loaded_quantity, 0)
        AS loaded_quantity,

    COALESCE(item_totals.unloaded_before_departure_quantity, 0)
        AS unloaded_before_departure_quantity,

    COALESCE(item_totals.returned_quantity, 0)
        AS returned_quantity,

    COALESCE(item_totals.lost_quantity, 0)
        AS lost_quantity,

    COALESCE(item_totals.written_off_quantity, 0)
        AS written_off_quantity,

    COALESCE(item_totals.unresolved_quantity, 0)
        AS unresolved_quantity,

    decision.decision,
    decision.reason AS decision_reason,
    decision.decided_by,
    decision.created_at AS decision_created_at

FROM transfer_requests tr

LEFT JOIN LATERAL (
    SELECT
        COUNT(*) AS item_count,

        COALESCE(
            SUM(balance.requested_quantity),
            0
        ) AS requested_quantity,

        COALESCE(
            SUM(balance.cancelled_quantity),
            0
        ) AS cancelled_quantity,

        COALESCE(
            SUM(balance.received_quantity),
            0
        ) AS received_quantity,

        COALESCE(
            SUM(balance.loaded_quantity),
            0
        ) AS loaded_quantity,

        COALESCE(
            SUM(balance.unloaded_before_departure_quantity),
            0
        ) AS unloaded_before_departure_quantity,

        COALESCE(
            SUM(balance.returned_quantity),
            0
        ) AS returned_quantity,

        COALESCE(
            SUM(balance.lost_quantity),
            0
        ) AS lost_quantity,

        COALESCE(
            SUM(balance.written_off_quantity),
            0
        ) AS written_off_quantity,

        COALESCE(
            SUM(balance.unresolved_quantity),
            0
        ) AS unresolved_quantity

    FROM transfer_request_items tri

    CROSS JOIN LATERAL
        get_transfer_request_item_execution_balance(tri.id)
        AS balance

    WHERE tri.transfer_request_id = tr.id
) item_totals ON TRUE

LEFT JOIN transfer_request_decisions decision
    ON decision.transfer_request_id = tr.id

WHERE tr.request_type = 'closure_salvage';


-- =========================================================
-- 4. INDEX FOR CLOSURE SALVAGE REQUEST LIFECYCLE QUERIES
-- =========================================================

CREATE INDEX IF NOT EXISTS
    idx_transfer_requests_closure_salvage_lifecycle
ON transfer_requests (
    status,
    created_at DESC
)
WHERE request_type = 'closure_salvage';


-- =========================================================
-- 5. KEEP REJECTED REQUESTS TERMINAL DURING RECALCULATION
-- =========================================================

CREATE OR REPLACE FUNCTION recalculate_transfer_request_status(
    p_transfer_request_id UUID
)
RETURNS TEXT
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;
    v_item RECORD;

    v_item_count INTEGER;
    v_total_received BIGINT;
    v_total_cancelled BIGINT;

    v_all_items_complete BOOLEAN;
    v_has_unresolved_cargo BOOLEAN;

    v_new_status TEXT;
BEGIN
    -- Lock the request before accessing its items.
    SELECT
        id,
        status,
        request_type
    INTO v_request
    FROM transfer_requests
    WHERE id = p_transfer_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    -- Terminal states must never be recalculated.
    IF v_request.status IN (
        'fulfilled',
        'partially_fulfilled',
        'cancelled',
        'rejected'
    ) THEN
        RETURN v_request.status;
    END IF;

    -- Draft and pending requests are not execution states.
    IF v_request.status IN ('draft', 'pending') THEN
        RETURN v_request.status;
    END IF;

    -- Lock request items in deterministic order.
    PERFORM tri.id
    FROM transfer_request_items tri
    WHERE tri.transfer_request_id = p_transfer_request_id
    ORDER BY tri.id
    FOR UPDATE OF tri;

    SELECT
        COUNT(*)::INTEGER,

        COALESCE(
            SUM(balance.received_quantity),
            0
        )::BIGINT,

        COALESCE(
            SUM(balance.cancelled_quantity),
            0
        )::BIGINT,

        COALESCE(
            BOOL_AND(
                balance.received_quantity
                + balance.cancelled_quantity
                = balance.requested_quantity
            ),
            FALSE
        ),

        COALESCE(
            BOOL_OR(balance.unresolved_quantity > 0),
            FALSE
        )

    INTO
        v_item_count,
        v_total_received,
        v_total_cancelled,
        v_all_items_complete,
        v_has_unresolved_cargo

    FROM transfer_request_items tri

    CROSS JOIN LATERAL
        get_transfer_request_item_execution_balance(tri.id)
        AS balance

    WHERE tri.transfer_request_id = p_transfer_request_id;

    IF v_item_count = 0 THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_HAS_NO_ITEMS';
    END IF;

    -- Validate every item before changing the request status.
    FOR v_item IN
        SELECT tri.id
        FROM transfer_request_items tri
        WHERE tri.transfer_request_id = p_transfer_request_id
        ORDER BY tri.id
    LOOP
        PERFORM validate_transfer_request_item_execution_balance(
            v_item.id
        );
    END LOOP;

    -- Completion depends only on received and cancelled quantities.
    -- Returns, losses and write-offs do not count as fulfilled quantity.
    IF v_all_items_complete THEN

        IF v_total_received = 0 THEN
            v_new_status := 'cancelled';

        ELSIF v_total_cancelled > 0 THEN
            v_new_status := 'partially_fulfilled';

        ELSE
            v_new_status := 'fulfilled';
        END IF;

    ELSIF v_has_unresolved_cargo THEN

        v_new_status := 'in_progress';

    ELSIF v_total_received > 0 THEN

        v_new_status := 'in_progress';

    ELSE

        v_new_status := 'approved';

    END IF;

    IF v_new_status IS DISTINCT FROM v_request.status THEN

        UPDATE transfer_requests
        SET
            status = v_new_status,

            completed_at =
                CASE
                    WHEN v_new_status IN (
                        'fulfilled',
                        'partially_fulfilled'
                    )
                    THEN NOW()
                    ELSE NULL
                END,

            cancelled_at =
                CASE
                    WHEN v_new_status = 'cancelled'
                    THEN NOW()
                    ELSE NULL
                END,

            updated_at = NOW()

        WHERE id = p_transfer_request_id;

    END IF;

    RETURN v_new_status;
END;
$$;


-- =========================================================
-- 6. VERIFY REQUIRED OBJECTS AND TRIGGERS
-- =========================================================

DO $$
BEGIN
    IF to_regclass(
        'public.transfer_requests'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRANSFER_REQUESTS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.transfer_request_items'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEMS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.transfer_request_status_history'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_STATUS_HISTORY_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.transfer_request_decisions'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_DECISIONS_TABLE_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.get_transfer_request_item_execution_balance(uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION 'REQUEST_ITEM_EXECUTION_BALANCE_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.validate_transfer_request_item_execution_balance(uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION 'REQUEST_ITEM_EXECUTION_VALIDATOR_NOT_FOUND';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_trigger t
        JOIN pg_class c
            ON c.oid = t.tgrelid
        JOIN pg_namespace n
            ON n.oid = c.relnamespace
        WHERE t.tgname = 'trg_transfer_request_status_transition_guard'
          AND c.relname = 'transfer_requests'
          AND n.nspname = 'public'
          AND NOT t.tgisinternal
    ) THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_STATUS_TRANSITION_TRIGGER_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.v_closure_salvage_request_lifecycle'
    ) IS NULL THEN
        RAISE EXCEPTION 'CLOSURE_SALVAGE_LIFECYCLE_VIEW_NOT_FOUND';
    END IF;
END;
$$;
