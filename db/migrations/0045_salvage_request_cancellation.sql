
BEGIN;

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
-- 2. IMMUTABLE REQUEST DECISION HISTORY
-- =========================================================

CREATE TABLE IF NOT EXISTS transfer_request_decisions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    transfer_request_id UUID NOT NULL
        REFERENCES transfer_requests(id)
        ON DELETE RESTRICT,

    decision TEXT NOT NULL
        CHECK (decision IN ('rejected', 'cancelled')),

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

CREATE INDEX IF NOT EXISTS idx_transfer_request_decisions_history
    ON transfer_request_decisions (
        transfer_request_id,
        created_at DESC
    );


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
-- 3. PROTECT TERMINAL STATUS TRANSITIONS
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

    SELECT request_type
    INTO v_request_type
    FROM transfer_requests
    WHERE id = NEW.id;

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
            b.received_quantity = 0
            AND b.cancelled_quantity = b.requested_quantity
            AND b.unresolved_quantity = 0
        )
    INTO v_all_items_cancelled
    FROM transfer_request_items tri
    CROSS JOIN LATERAL
        get_transfer_request_item_execution_balance(tri.id) b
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
-- 4. REJECT A PENDING CLOSURE SALVAGE REQUEST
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

    IF NULLIF(BTRIM(p_reason), '') IS NULL
       OR LENGTH(BTRIM(p_reason)) > 2000 THEN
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

    IF EXISTS (
        SELECT 1
        FROM transfer_request_sources trs
        JOIN transfer_request_items tri
          ON tri.id = trs.transfer_request_item_id
        JOIN inventory_reservations ir
          ON ir.transfer_request_source_id = trs.id
        WHERE tri.transfer_request_id = p_transfer_request_id
          AND ir.reserved_quantity
              > ir.consumed_quantity + ir.released_quantity
    ) THEN
        RAISE EXCEPTION
            'PENDING_REQUEST_MUST_NOT_HAVE_ACTIVE_RESERVATIONS';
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
-- 5. CANCEL AN APPROVED CLOSURE SALVAGE REQUEST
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
    v_item RECORD;
    v_balance RECORD;
    v_reservation_payload JSONB;

    v_cancel_quantity BIGINT;
    v_operation_key UUID;
    v_old_status TEXT;
    v_new_status TEXT;
BEGIN
    IF p_transfer_request_id IS NULL
       OR p_user_id IS NULL THEN
        RAISE EXCEPTION 'REQUIRED_ARGUMENT_MISSING';
    END IF;

    IF NULLIF(BTRIM(p_reason), '') IS NULL
       OR LENGTH(BTRIM(p_reason)) > 2000 THEN
        RAISE EXCEPTION 'CANCELLATION_REASON_REQUIRED';
    END IF;

    IF NOT user_can_approve_transfer_request(p_user_id) THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_APPROVAL_FORBIDDEN';
    END IF;

    -- Lock the request before its items, sources and reservations.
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

    IF v_request.created_by = p_user_id THEN
        RAISE EXCEPTION
            'REQUEST_CREATOR_CANNOT_CANCEL_OWN_REQUEST';
    END IF;

    -- Lock request items in a deterministic order.
    PERFORM tri.id
    FROM transfer_request_items tri
    WHERE tri.transfer_request_id = p_transfer_request_id
    ORDER BY tri.id
    FOR UPDATE OF tri;

    -- No unresolved cargo may remain when the request is cancelled.
    IF EXISTS (
        SELECT 1
        FROM transfer_request_items tri
        CROSS JOIN LATERAL
            get_transfer_request_item_execution_balance(tri.id) b
        WHERE tri.transfer_request_id = p_transfer_request_id
          AND b.unresolved_quantity <> 0
    ) THEN
        RAISE EXCEPTION
            'CANNOT_CANCEL_REQUEST_WITH_UNRESOLVED_CARGO';
    END IF;

    -- One immutable decision per request.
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

    -- Cancel only the remaining unreceived quantity.
    -- The existing item cancellation function records:
    --   * cancelled item quantity;
    --   * source allocation attribution;
    --   * reservation release movements;
    --   * immutable cancellation history.
    FOR v_item IN
        SELECT
            tri.id,
            tri.requested_quantity,
            tri.cancelled_quantity
        FROM transfer_request_items tri
        WHERE tri.transfer_request_id = p_transfer_request_id
        ORDER BY tri.id
    LOOP
        SELECT *
        INTO v_balance
        FROM get_transfer_request_item_execution_balance(v_item.id);

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
        END IF;

        IF v_balance.unresolved_quantity <> 0 THEN
            RAISE EXCEPTION
                'CANNOT_CANCEL_REQUEST_WITH_UNRESOLVED_CARGO';
        END IF;

        v_cancel_quantity :=
            v_balance.requested_quantity
            - v_balance.cancelled_quantity
            - v_balance.received_quantity;

        IF v_cancel_quantity < 0 THEN
            RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_ITEM_BALANCE';
        END IF;

        IF v_cancel_quantity = 0 THEN
            CONTINUE;
        END IF;

        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'reservation_id', ir.id,
                    'quantity',
                    ir.reserved_quantity
                    - ir.consumed_quantity
                    - ir.released_quantity
                )
                ORDER BY ir.id
            ),
            '[]'::JSONB
        )
        INTO v_reservation_payload
        FROM inventory_reservations ir
        JOIN transfer_request_sources trs
          ON trs.id = ir.transfer_request_source_id
        WHERE trs.transfer_request_item_id = v_item.id
          AND ir.reserved_quantity
              > ir.consumed_quantity + ir.released_quantity;

        v_operation_key := gen_random_uuid();

        PERFORM cancel_transfer_request_quantity(
            v_item.id,
            v_cancel_quantity::INTEGER,
            v_reservation_payload,
            p_user_id,
            v_operation_key,
            BTRIM(p_reason)
        );
    END LOOP;

    -- No further shipment may use these source allocations.
    UPDATE transfer_request_sources trs
    SET
        is_active = FALSE,
        updated_at = NOW()
    FROM transfer_request_items tri
    WHERE tri.id = trs.transfer_request_item_id
      AND tri.transfer_request_id = p_transfer_request_id
      AND trs.is_active = TRUE;

    -- Recalculate status rather than forcing 'cancelled'.
    -- A request with already received quantities is partially fulfilled.
    v_old_status := v_request.status;

    v_new_status :=
        recalculate_transfer_request_status(p_transfer_request_id);

    SELECT status
    INTO v_new_status
    FROM transfer_requests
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
        v_old_status,
        v_new_status,
        BTRIM(p_reason),
        jsonb_build_object(
            'request_type', 'closure_salvage',
            'remaining_reservations_released', TRUE,
            'unresolved_cargo', FALSE
        ),
        p_user_id
    );

    RETURN p_transfer_request_id;
END;
$$;


-- =========================================================
-- 6. CANCELLATION STATUS MONITORING
-- =========================================================

CREATE OR REPLACE VIEW v_closure_salvage_cancellation_status AS
WITH item_totals AS (
    SELECT
        tri.transfer_request_id,
        COUNT(*) AS item_count,
        COALESCE(SUM(tri.requested_quantity), 0)
            AS requested_quantity,
        COALESCE(SUM(tri.cancelled_quantity), 0)
            AS cancelled_quantity
    FROM transfer_request_items tri
    GROUP BY tri.transfer_request_id
),

cargo_totals AS (
    SELECT
        tri.transfer_request_id,

        COALESCE(SUM(b.received_quantity), 0)
            AS received_quantity,

        COALESCE(SUM(b.unresolved_quantity), 0)
            AS unresolved_quantity

    FROM transfer_request_items tri
    CROSS JOIN LATERAL
        get_transfer_request_item_execution_balance(tri.id) b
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

    COALESCE(items.requested_quantity, 0)
        AS requested_quantity,

    COALESCE(items.cancelled_quantity, 0)
        AS cancelled_quantity,

    COALESCE(cargo.received_quantity, 0)
        AS received_quantity,

    COALESCE(cargo.unresolved_quantity, 0)
        AS unresolved_quantity,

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

LEFT JOIN cargo_totals cargo
  ON cargo.transfer_request_id = tr.id

LEFT JOIN reservation_totals reservations
  ON reservations.transfer_request_id = tr.id

WHERE tr.request_type = 'closure_salvage';


-- =========================================================
-- 7. VERIFY REQUIRED DEPENDENCIES
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.cancel_transfer_request_quantity(uuid,integer,jsonb,uuid,uuid,text)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'TRANSFER_REQUEST_ITEM_CANCELLATION_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.recalculate_transfer_request_status(uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'TRANSFER_REQUEST_STATUS_RECALCULATION_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.get_transfer_request_item_execution_balance(uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'TRANSFER_REQUEST_EXECUTION_BALANCE_FUNCTION_NOT_FOUND';
    END IF;
END;
$$;

COMMIT;
