-- =========================================================
-- 1. SUPPORT REJECTED TRANSFER REQUESTS
-- =========================================================

ALTER TABLE transfer_requests
    DROP CONSTRAINT IF EXISTS transfer_requests_status_check;

ALTER TABLE transfer_requests
    ADD CONSTRAINT transfer_requests_status_check
    CHECK (
        status IN (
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
-- 2. DECISION HISTORY
-- =========================================================

CREATE TABLE transfer_request_decisions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    transfer_request_id UUID NOT NULL
        REFERENCES transfer_requests(id)
        ON DELETE RESTRICT,

    decision TEXT NOT NULL
        CHECK (
            decision IN ('rejected', 'cancelled')
        ),

    reason TEXT NOT NULL
        CHECK (
            LENGTH(BTRIM(reason)) BETWEEN 1 AND 2000
        ),

    decided_by UUID NOT NULL
        REFERENCES users(id)
        ON DELETE RESTRICT,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT uq_transfer_request_decision
        UNIQUE (transfer_request_id)
);

CREATE INDEX idx_transfer_request_decisions_history
    ON transfer_request_decisions (
        transfer_request_id,
        created_at DESC
    );


-- =========================================================
-- 3. PROTECT DECISION HISTORY
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_transfer_request_decision_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'TRANSFER_REQUEST_DECISION_IMMUTABLE';
END;
$$;

DROP TRIGGER IF EXISTS trg_transfer_request_decisions_immutable
ON transfer_request_decisions;

CREATE TRIGGER trg_transfer_request_decisions_immutable
BEFORE UPDATE OR DELETE
ON transfer_request_decisions
FOR EACH ROW
EXECUTE FUNCTION prevent_transfer_request_decision_mutation();


-- =========================================================
-- 4. PROTECT CLOSURE SALVAGE TERMINAL TRANSITIONS
-- =========================================================

CREATE OR REPLACE FUNCTION guard_transfer_request_terminal_status()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_request_type TEXT;
    v_has_decision BOOLEAN;
    v_all_items_cancelled BOOLEAN;
BEGIN
    IF NEW.status IS NOT DISTINCT FROM OLD.status
       OR NEW.status NOT IN ('rejected', 'cancelled') THEN
        RETURN NEW;
    END IF;

    SELECT tr.request_type
    INTO v_request_type
    FROM transfer_requests tr
    WHERE tr.id = NEW.id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    IF v_request_type <> 'closure_salvage' THEN
        RETURN NEW;
    END IF;

    SELECT EXISTS (
        SELECT 1
        FROM transfer_request_decisions d
        WHERE d.transfer_request_id = NEW.id
          AND d.decision = NEW.status
    )
    INTO v_has_decision;

    IF v_has_decision THEN
        RETURN NEW;
    END IF;

    IF NEW.status = 'rejected' THEN
        RAISE EXCEPTION
            'TRANSFER_REQUEST_TERMINAL_TRANSITION_REQUIRES_DECISION';
    END IF;

    SELECT
        COUNT(*) > 0
        AND BOOL_AND(
            balance.received_quantity = 0
            AND balance.cancelled_quantity =
                balance.requested_quantity
            AND balance.unresolved_quantity = 0
        )
    INTO v_all_items_cancelled
    FROM transfer_request_items tri
    CROSS JOIN LATERAL
        get_transfer_request_item_execution_balance(tri.id)
        AS balance
    WHERE tri.transfer_request_id = NEW.id;

    IF COALESCE(v_all_items_cancelled, FALSE) THEN
        RETURN NEW;
    END IF;

    RAISE EXCEPTION
        'TRANSFER_REQUEST_TERMINAL_TRANSITION_REQUIRES_DECISION';
END;
$$;

DROP TRIGGER IF EXISTS trg_transfer_request_terminal_status_guard
ON transfer_requests;

CREATE TRIGGER trg_transfer_request_terminal_status_guard
BEFORE UPDATE OF status
ON transfer_requests
FOR EACH ROW
EXECUTE FUNCTION guard_transfer_request_terminal_status();


-- =========================================================
-- 5. REJECT CLOSURE SALVAGE REQUEST
-- =========================================================

CREATE OR REPLACE FUNCTION reject_closure_salvage_request(
    p_transfer_request_id UUID,
    p_user_id UUID,
    p_reason TEXT
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;
BEGIN
    IF p_transfer_request_id IS NULL
       OR p_user_id IS NULL THEN
        RAISE EXCEPTION 'REQUIRED_ARGUMENT_MISSING';
    END IF;

    IF p_reason IS NULL
       OR LENGTH(BTRIM(p_reason)) NOT BETWEEN 1 AND 2000 THEN
        RAISE EXCEPTION 'REJECTION_REASON_REQUIRED';
    END IF;

    IF NOT user_can_approve_transfer_request(p_user_id) THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_APPROVAL_FORBIDDEN';
    END IF;

    SELECT
        id,
        request_type,
        status,
        created_by
    INTO v_request
    FROM transfer_requests
    WHERE id = p_transfer_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    IF v_request.request_type <> 'closure_salvage' THEN
        RAISE EXCEPTION 'NOT_A_CLOSURE_SALVAGE_REQUEST';
    END IF;

    IF v_request.status <> 'pending' THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_PENDING';
    END IF;

    IF v_request.created_by = p_user_id THEN
        RAISE EXCEPTION
            'REQUEST_CREATOR_CANNOT_REJECT_OWN_REQUEST';
    END IF;

    INSERT INTO transfer_request_decisions (
        transfer_request_id,
        decision,
        reason,
        decided_by
    )
    VALUES (
        p_transfer_request_id,
        'rejected',
        BTRIM(p_reason),
        p_user_id
    );

    UPDATE transfer_requests
    SET
        status = 'rejected',
        updated_at = NOW()
    WHERE id = p_transfer_request_id;

    INSERT INTO transfer_request_events (
        transfer_request_id,
        event_type,
        old_status,
        new_status,
        description,
        metadata,
        created_by
    )
    VALUES (
        p_transfer_request_id,
        'rejected',
        'pending',
        'rejected',
        BTRIM(p_reason),
        jsonb_build_object(
            'request_type', 'closure_salvage'
        ),
        p_user_id
    );

    RETURN p_transfer_request_id;
END;
$$;


-- =========================================================
-- 6. CANCEL APPROVED CLOSURE SALVAGE REQUEST
-- =========================================================

CREATE OR REPLACE FUNCTION cancel_closure_salvage_request(
    p_transfer_request_id UUID,
    p_user_id UUID,
    p_reason TEXT
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;
    v_reservation RECORD;
    v_remaining BIGINT;
    v_operation_key UUID;
BEGIN
    IF p_transfer_request_id IS NULL
       OR p_user_id IS NULL THEN
        RAISE EXCEPTION 'REQUIRED_ARGUMENT_MISSING';
    END IF;

    IF p_reason IS NULL
       OR LENGTH(BTRIM(p_reason)) NOT BETWEEN 1 AND 2000 THEN
        RAISE EXCEPTION 'CANCELLATION_REASON_REQUIRED';
    END IF;

    IF NOT user_can_approve_transfer_request(p_user_id) THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_APPROVAL_FORBIDDEN';
    END IF;

    SELECT
        id,
        request_type,
        status,
        created_by
    INTO v_request
    FROM transfer_requests
    WHERE id = p_transfer_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    IF v_request.request_type <> 'closure_salvage' THEN
        RAISE EXCEPTION 'NOT_A_CLOSURE_SALVAGE_REQUEST';
    END IF;

    IF v_request.status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION
            'ONLY_APPROVED_OR_IN_PROGRESS_REQUEST_CAN_BE_CANCELLED';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM inventory_reservations ir
        JOIN transfer_request_sources trs
            ON trs.id = ir.transfer_request_source_id
        JOIN transfer_request_items tri
            ON tri.id = trs.transfer_request_item_id
        WHERE tri.transfer_request_id = p_transfer_request_id
          AND ir.consumed_quantity > 0
    ) THEN
        RAISE EXCEPTION
            'CANNOT_CANCEL_REQUEST_WITH_CONSUMED_RESERVATIONS';
    END IF;

    INSERT INTO transfer_request_decisions (
        transfer_request_id,
        decision,
        reason,
        decided_by
    )
    VALUES (
        p_transfer_request_id,
        'cancelled',
        BTRIM(p_reason),
        p_user_id
    );

    FOR v_reservation IN
        SELECT
            ir.id,
            ir.reserved_quantity,
            ir.consumed_quantity,
            ir.released_quantity
        FROM inventory_reservations ir
        JOIN transfer_request_sources trs
            ON trs.id = ir.transfer_request_source_id
        JOIN transfer_request_items tri
            ON tri.id = trs.transfer_request_item_id
        WHERE tri.transfer_request_id = p_transfer_request_id
        ORDER BY ir.id
        FOR UPDATE OF ir
    LOOP
        v_remaining :=
            v_reservation.reserved_quantity::BIGINT
            - v_reservation.consumed_quantity::BIGINT
            - v_reservation.released_quantity::BIGINT;

        IF v_remaining < 0 THEN
            RAISE EXCEPTION 'INVALID_RESERVATION_BALANCE';
        END IF;

        IF v_remaining > 0 THEN
            v_operation_key := gen_random_uuid();

            PERFORM release_inventory_reservation(
                v_reservation.id,
                v_remaining::INTEGER,
                BTRIM(p_reason),
                'transfer_request',
                p_transfer_request_id,
                p_user_id,
                v_operation_key
            );
        END IF;
    END LOOP;

    UPDATE transfer_request_sources
    SET
        is_active = FALSE,
        updated_at = NOW()
    WHERE id IN (
        SELECT trs.id
        FROM transfer_request_sources trs
        JOIN transfer_request_items tri
            ON tri.id = trs.transfer_request_item_id
        WHERE tri.transfer_request_id = p_transfer_request_id
    );

    UPDATE transfer_requests
    SET
        status = 'cancelled',
        cancelled_at = NOW(),
        updated_at = NOW()
    WHERE id = p_transfer_request_id;

    INSERT INTO transfer_request_events (
        transfer_request_id,
        event_type,
        old_status,
        new_status,
        description,
        metadata,
        created_by
    )
    VALUES (
        p_transfer_request_id,
        'cancelled',
        v_request.status,
        'cancelled',
        BTRIM(p_reason),
        jsonb_build_object(
            'request_type', 'closure_salvage',
            'reservations_released', TRUE
        ),
        p_user_id
    );

    RETURN p_transfer_request_id;
END;
$$;


-- =========================================================
-- 7. CANCELLATION STATUS MONITORING
-- =========================================================

CREATE OR REPLACE VIEW v_closure_salvage_cancellation_status AS
WITH item_totals AS (
    SELECT
        tri.transfer_request_id,
        COUNT(*) AS item_count
    FROM transfer_request_items tri
    GROUP BY tri.transfer_request_id
),

reservation_totals AS (
    SELECT
        tri.transfer_request_id,

        COALESCE(SUM(ir.reserved_quantity), 0)
            AS total_reserved_quantity,

        COALESCE(SUM(ir.consumed_quantity), 0)
            AS total_consumed_quantity,

        COALESCE(SUM(ir.released_quantity), 0)
            AS total_released_quantity,

        COALESCE(
            SUM(
                ir.reserved_quantity
                - ir.consumed_quantity
                - ir.released_quantity
            ),
            0
        ) AS remaining_reserved_quantity

    FROM transfer_request_items tri

    JOIN transfer_request_sources trs
        ON trs.transfer_request_item_id = tri.id

    JOIN inventory_reservations ir
        ON ir.transfer_request_source_id = trs.id

    GROUP BY tri.transfer_request_id
)

SELECT
    tr.id AS transfer_request_id,
    tr.request_number,
    tr.status,

    COALESCE(items.item_count, 0)
        AS item_count,

    COALESCE(reservations.total_reserved_quantity, 0)
        AS total_reserved_quantity,

    COALESCE(reservations.total_consumed_quantity, 0)
        AS total_consumed_quantity,

    COALESCE(reservations.total_released_quantity, 0)
        AS total_released_quantity,

    COALESCE(reservations.remaining_reserved_quantity, 0)
        AS remaining_reserved_quantity

FROM transfer_requests tr

LEFT JOIN item_totals items
    ON items.transfer_request_id = tr.id

LEFT JOIN reservation_totals reservations
    ON reservations.transfer_request_id = tr.id

WHERE tr.request_type = 'closure_salvage';