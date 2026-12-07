-- =========================================================
-- 1. RECALCULATE TRANSFER REQUEST EXECUTION STATUS
-- =========================================================

CREATE OR REPLACE FUNCTION recalculate_transfer_request_status(
    p_request_id UUID
)
RETURNS TEXT
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;

    v_item_count BIGINT;
    v_total_requested BIGINT;
    v_total_cancelled BIGINT;
    v_total_received BIGINT;
    v_total_unresolved BIGINT;

    v_all_items_accounted BOOLEAN;
    v_has_shipments BOOLEAN;

    v_new_status TEXT;
BEGIN
    IF p_request_id IS NULL THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ID_REQUIRED';
    END IF;

    -- Canonical first lock: transfer request.
    SELECT
        id,
        status
    INTO v_request
    FROM transfer_requests
    WHERE id = p_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    -- Draft and pending requests are controlled by their
    -- submission and approval lifecycle.
    IF v_request.status IN ('draft', 'pending') THEN
        RETURN v_request.status;
    END IF;

    -- Terminal statuses must not be reopened by a cargo
    -- operation or quantity recalculation.
    IF v_request.status IN (
        'fulfilled',
        'partially_fulfilled',
        'cancelled',
        'rejected'
    ) THEN
        RETURN v_request.status;
    END IF;

    SELECT
        COUNT(*)::BIGINT,
        COALESCE(SUM(tri.requested_quantity), 0)::BIGINT,
        COALESCE(SUM(tri.cancelled_quantity), 0)::BIGINT
    INTO
        v_item_count,
        v_total_requested,
        v_total_cancelled
    FROM transfer_request_items tri
    WHERE tri.transfer_request_id = p_request_id;

    IF v_item_count = 0 THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_HAS_NO_ITEMS';
    END IF;

    IF v_total_requested <= 0 THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_INVALID_REQUESTED_QUANTITY';
    END IF;

    IF v_total_cancelled > v_total_requested THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_CANCELLED_QUANTITY_EXCEEDED';
    END IF;

    -- Calculate physical receipt quantity and unresolved
    -- cargo from immutable cargo operation history.
    SELECT
        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'receive'
            ),
            0
        )::BIGINT,

        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'load'
            ),
            0
        )::BIGINT
        -
        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'unload_before_departure'
            ),
            0
        )::BIGINT
        -
        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'receive'
            ),
            0
        )::BIGINT
        -
        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'return'
            ),
            0
        )::BIGINT
        -
        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'loss'
            ),
            0
        )::BIGINT
        -
        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'writeoff'
            ),
            0
        )::BIGINT
    INTO
        v_total_received,
        v_total_unresolved
    FROM shipments s
    JOIN shipment_items si
        ON si.shipment_id = s.id
    JOIN shipment_cargo_operations sco
        ON sco.shipment_item_id = si.id
    WHERE s.transfer_request_id = p_request_id;

    IF v_total_received + v_total_cancelled > v_total_requested THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_COMPLETED_QUANTITY_EXCEEDED';
    END IF;

    IF v_total_unresolved < 0 THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NEGATIVE_UNRESOLVED_CARGO';
    END IF;

    SELECT EXISTS (
        SELECT 1
        FROM shipments s
        WHERE s.transfer_request_id = p_request_id
    )
    INTO v_has_shipments;

    -- All requested quantities must be physically accounted
    -- for before the request can reach a terminal status.
    --
    -- Unresolved cargo is deliberately excluded from the
    -- completed/cancelled quantity calculation.
    SELECT NOT EXISTS (
        SELECT 1
        FROM transfer_request_items tri
        WHERE tri.transfer_request_id = p_request_id
          AND (
              COALESCE(
                  (
                      SELECT SUM(sco.quantity)
                      FROM shipment_items si
                      JOIN shipments s
                          ON s.id = si.shipment_id
                      JOIN shipment_cargo_operations sco
                          ON sco.shipment_item_id = si.id
                      WHERE s.transfer_request_id = p_request_id
                        AND si.product_id = tri.product_id
                        AND sco.operation_type = 'receive'
                  ),
                  0
              )
              + tri.cancelled_quantity
              <> tri.requested_quantity
          )
    )
    INTO v_all_items_accounted;

    IF v_all_items_accounted
       AND v_total_unresolved = 0 THEN

        IF v_total_received = 0 THEN
            v_new_status := 'cancelled';

        ELSIF v_total_cancelled > 0 THEN
            v_new_status := 'partially_fulfilled';

        ELSE
            v_new_status := 'fulfilled';
        END IF;

    ELSIF v_total_unresolved > 0
       OR v_total_received > 0
       OR v_has_shipments THEN

        v_new_status := 'in_progress';

    ELSE
        v_new_status := 'approved';
    END IF;

    UPDATE transfer_requests
    SET
        status = v_new_status,

        completed_at = CASE
            WHEN v_new_status IN (
                'fulfilled',
                'partially_fulfilled'
            )
                THEN COALESCE(completed_at, NOW())
            ELSE NULL
        END,

        cancelled_at = CASE
            WHEN v_new_status = 'cancelled'
                THEN COALESCE(cancelled_at, NOW())
            ELSE NULL
        END,

        updated_at = NOW()
    WHERE id = p_request_id
      AND status IS DISTINCT FROM v_new_status;

    RETURN v_new_status;
END;
$$;


-- =========================================================
-- 2. RECALCULATE AFTER CARGO OPERATIONS
-- =========================================================

CREATE OR REPLACE FUNCTION trigger_recalculate_transfer_request_after_cargo_operation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_request_id UUID;
BEGIN
    SELECT s.transfer_request_id
    INTO v_request_id
    FROM shipment_items si
    JOIN shipments s
        ON s.id = si.shipment_id
    WHERE si.id = NEW.shipment_item_id;

    IF v_request_id IS NOT NULL THEN
        PERFORM recalculate_transfer_request_status(
            v_request_id
        );
    END IF;

    RETURN NEW;
END;
$$;


DROP TRIGGER IF EXISTS
    transfer_request_recalculate_after_cargo_receipt
ON shipment_cargo_operations;

DROP TRIGGER IF EXISTS
    recalculate_request_after_cargo_operation
ON shipment_cargo_operations;

CREATE TRIGGER recalculate_request_after_cargo_operation
AFTER INSERT
ON shipment_cargo_operations
FOR EACH ROW
EXECUTE FUNCTION
    trigger_recalculate_transfer_request_after_cargo_operation();


-- =========================================================
-- 3. RECALCULATE AFTER REQUEST ITEM CANCELLATION
-- =========================================================

CREATE OR REPLACE FUNCTION trigger_recalculate_transfer_request_after_cancellation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.transfer_request_id IS DISTINCT FROM OLD.transfer_request_id THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_REQUEST_IMMUTABLE';
    END IF;

    PERFORM recalculate_transfer_request_status(
        NEW.transfer_request_id
    );

    RETURN NEW;
END;
$$;


DROP TRIGGER IF EXISTS
    transfer_request_recalculate_after_cancellation
ON transfer_request_items;

CREATE TRIGGER transfer_request_recalculate_after_cancellation
AFTER UPDATE OF cancelled_quantity
ON transfer_request_items
FOR EACH ROW
WHEN (
    OLD.cancelled_quantity IS DISTINCT FROM NEW.cancelled_quantity
)
EXECUTE FUNCTION
    trigger_recalculate_transfer_request_after_cancellation();


-- =========================================================
-- 4. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.recalculate_transfer_request_status(uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'TRANSFER_REQUEST_STATUS_FUNCTION_NOT_CREATED';
    END IF;

    IF to_regprocedure(
        'public.trigger_recalculate_transfer_request_after_cargo_operation()'
    ) IS NULL THEN
        RAISE EXCEPTION
            'TRANSFER_REQUEST_CARGO_TRIGGER_FUNCTION_NOT_CREATED';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_trigger t
        JOIN pg_class c
            ON c.oid = t.tgrelid
        JOIN pg_namespace n
            ON n.oid = c.relnamespace
        WHERE t.tgname = 'recalculate_request_after_cargo_operation'
          AND c.relname = 'shipment_cargo_operations'
          AND n.nspname = 'public'
          AND NOT t.tgisinternal
    ) THEN
        RAISE EXCEPTION
            'TRANSFER_REQUEST_CARGO_TRIGGER_NOT_CREATED';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_trigger t
        JOIN pg_class c
            ON c.oid = t.tgrelid
        JOIN pg_namespace n
            ON n.oid = c.relnamespace
        WHERE t.tgname = 'transfer_request_recalculate_after_cancellation'
          AND c.relname = 'transfer_request_items'
          AND n.nspname = 'public'
          AND NOT t.tgisinternal
    ) THEN
        RAISE EXCEPTION
            'TRANSFER_REQUEST_CANCELLATION_TRIGGER_NOT_CREATED';
    END IF;
END;
$$;