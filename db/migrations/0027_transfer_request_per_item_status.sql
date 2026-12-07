-- =========================================================
-- 1. CALCULATE PHYSICAL CARGO BALANCE FOR A REQUEST ITEM
-- =========================================================

CREATE OR REPLACE FUNCTION get_transfer_request_item_execution_balance(
    p_transfer_request_item_id UUID
)
RETURNS TABLE (
    requested_quantity BIGINT,
    cancelled_quantity BIGINT,
    received_quantity BIGINT,
    loaded_quantity BIGINT,
    unloaded_before_departure_quantity BIGINT,
    returned_quantity BIGINT,
    lost_quantity BIGINT,
    written_off_quantity BIGINT,
    unresolved_quantity BIGINT
)
LANGUAGE sql
STABLE
AS $$
    SELECT
        tri.requested_quantity::BIGINT,
        tri.cancelled_quantity::BIGINT,

        COALESCE(cargo.received_quantity, 0)::BIGINT,
        COALESCE(cargo.loaded_quantity, 0)::BIGINT,
        COALESCE(cargo.unloaded_quantity, 0)::BIGINT,
        COALESCE(cargo.returned_quantity, 0)::BIGINT,
        COALESCE(cargo.lost_quantity, 0)::BIGINT,
        COALESCE(cargo.written_off_quantity, 0)::BIGINT,

        (
            COALESCE(cargo.loaded_quantity, 0)
            - COALESCE(cargo.unloaded_quantity, 0)
            - COALESCE(cargo.received_quantity, 0)
            - COALESCE(cargo.returned_quantity, 0)
            - COALESCE(cargo.lost_quantity, 0)
            - COALESCE(cargo.written_off_quantity, 0)
        )::BIGINT

    FROM transfer_request_items tri

    LEFT JOIN LATERAL (
        SELECT
            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'load'
                ),
                0
            ) AS loaded_quantity,

            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'receive'
                ),
                0
            ) AS received_quantity,

            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'unload_before_departure'
                ),
                0
            ) AS unloaded_quantity,

            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'return'
                ),
                0
            ) AS returned_quantity,

            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'loss'
                ),
                0
            ) AS lost_quantity,

            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'writeoff'
                ),
                0
            ) AS written_off_quantity

        FROM transfer_request_sources trs

        JOIN shipment_items si
            ON si.transfer_request_source_id = trs.id

        JOIN shipment_cargo_operations sco
            ON sco.shipment_item_id = si.id

        WHERE trs.transfer_request_item_id = tri.id
    ) cargo ON TRUE

    WHERE tri.id = p_transfer_request_item_id;
$$;


-- =========================================================
-- 2. VALIDATE REQUEST ITEM EXECUTION BALANCE
-- =========================================================

CREATE OR REPLACE FUNCTION validate_transfer_request_item_execution_balance(
    p_transfer_request_item_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_balance RECORD;
BEGIN
    SELECT *
    INTO v_balance
    FROM get_transfer_request_item_execution_balance(
        p_transfer_request_item_id
    );

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;

    IF v_balance.requested_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_REQUESTED_QUANTITY';
    END IF;

    IF v_balance.cancelled_quantity < 0
       OR v_balance.cancelled_quantity >
          v_balance.requested_quantity THEN
        RAISE EXCEPTION 'CANCELLED_QUANTITY_EXCEEDS_REQUESTED';
    END IF;

    IF v_balance.received_quantity < 0
       OR v_balance.received_quantity >
          v_balance.requested_quantity THEN
        RAISE EXCEPTION 'RECEIVED_QUANTITY_EXCEEDS_REQUESTED';
    END IF;

    IF v_balance.received_quantity
       + v_balance.cancelled_quantity
       > v_balance.requested_quantity THEN
        RAISE EXCEPTION 'COMPLETED_QUANTITY_EXCEEDS_REQUESTED';
    END IF;

    IF v_balance.unresolved_quantity < 0 THEN
        RAISE EXCEPTION 'NEGATIVE_UNRESOLVED_CARGO_BALANCE';
    END IF;

    IF v_balance.received_quantity
       + v_balance.cancelled_quantity
       + v_balance.unresolved_quantity
       > v_balance.requested_quantity THEN
        RAISE EXCEPTION 'REQUEST_ITEM_PHYSICAL_QUANTITY_EXCEEDED';
    END IF;
END;
$$;


-- =========================================================
-- 3. LOCK REQUEST BEFORE CARGO OPERATION
-- =========================================================

CREATE OR REPLACE FUNCTION lock_transfer_request_before_cargo_operation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_reference RECORD;

    v_request RECORD;
    v_request_item RECORD;
    v_source RECORD;
    v_trip RECORD;
    v_shipment RECORD;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'CARGO_OPERATIONS_ARE_IMMUTABLE';
    END IF;

    IF NEW.shipment_item_id IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_REQUIRED';
    END IF;

    -- Discover identifiers without acquiring row locks.
    SELECT
        si.id AS shipment_item_id,
        si.shipment_id,
        si.transfer_request_source_id,
        s.trip_id,
        trs.transfer_request_id,
        trs.transfer_request_item_id
    INTO v_reference
    FROM shipment_items si
    JOIN shipments s
        ON s.id = si.shipment_id
    JOIN transfer_request_sources trs
        ON trs.id = si.transfer_request_source_id
    WHERE si.id = NEW.shipment_item_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    -- 1. Transfer request.
    SELECT
        id,
        status
    INTO v_request
    FROM transfer_requests
    WHERE id = v_reference.transfer_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    IF v_request.status NOT IN (
        'approved',
        'in_progress'
    ) THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_EXECUTABLE';
    END IF;

    -- 2. Request item.
    SELECT
        id,
        transfer_request_id
    INTO v_request_item
    FROM transfer_request_items
    WHERE id = v_reference.transfer_request_item_id
      AND transfer_request_id = v_request.id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;

    -- 3. Source allocation.
    SELECT
        id,
        transfer_request_id,
        transfer_request_item_id
    INTO v_source
    FROM transfer_request_sources
    WHERE id = v_reference.transfer_request_source_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    IF v_source.transfer_request_id <> v_request.id
       OR v_source.transfer_request_item_id <> v_request_item.id THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_SOURCE_MISMATCH';
    END IF;

    -- 4. Trip before shipment.
    IF v_reference.trip_id IS NOT NULL THEN
        SELECT id, status
        INTO v_trip
        FROM trips
        WHERE id = v_reference.trip_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRIP_NOT_FOUND';
        END IF;
    END IF;

    -- 5. Shipment and shipment item.
    SELECT
        s.id,
        s.trip_id,
        s.status,
        si.id AS shipment_item_id
    INTO v_shipment
    FROM shipments s
    JOIN shipment_items si
        ON si.shipment_id = s.id
    WHERE s.id = v_reference.shipment_id
      AND si.id = v_reference.shipment_item_id
    FOR UPDATE OF s, si;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    IF v_shipment.trip_id IS DISTINCT FROM v_reference.trip_id THEN
        RAISE EXCEPTION 'SHIPMENT_TRIP_CHANGED';
    END IF;

    RETURN NEW;
END;
$$;


-- Trigger names determine execution order in PostgreSQL.
-- This trigger must execute before shipment-level cargo
-- capacity triggers so the request lock is acquired first.

DROP TRIGGER IF EXISTS
    trg_00_transfer_request_cargo_lock
ON shipment_cargo_operations;

CREATE TRIGGER trg_00_transfer_request_cargo_lock
BEFORE INSERT
ON shipment_cargo_operations
FOR EACH ROW
EXECUTE FUNCTION lock_transfer_request_before_cargo_operation();


-- =========================================================
-- 4. RECALCULATE TRANSFER REQUEST STATUS
-- =========================================================

CREATE OR REPLACE FUNCTION recalculate_transfer_request_status(
    p_transfer_request_id UUID
)
RETURNS TEXT
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;

    v_item_count INTEGER;

    v_total_received BIGINT;
    v_total_cancelled BIGINT;
    v_total_unresolved BIGINT;

    v_all_items_complete BOOLEAN;

    v_new_status TEXT;
BEGIN
    IF p_transfer_request_id IS NULL THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ID_REQUIRED';
    END IF;

    -- The request is always the first lock.
    SELECT *
    INTO v_request
    FROM transfer_requests
    WHERE id = p_transfer_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    -- Terminal states are controlled by dedicated workflows.
    IF v_request.status IN (
        'fulfilled',
        'partially_fulfilled',
        'cancelled'
    ) THEN
        RETURN v_request.status;
    END IF;

    -- Submission and approval control these states.
    IF v_request.status IN ('draft', 'pending') THEN
        RETURN v_request.status;
    END IF;

    SELECT
        COUNT(*)::INTEGER,

        COALESCE(
            SUM(balance.received_quantity),
            0
        ),

        COALESCE(
            SUM(balance.cancelled_quantity),
            0
        ),

        COALESCE(
            SUM(balance.unresolved_quantity),
            0
        ),

        COALESCE(
            BOOL_AND(
                balance.received_quantity
                + balance.cancelled_quantity
                = balance.requested_quantity
            ),
            FALSE
        )

    INTO
        v_item_count,
        v_total_received,
        v_total_cancelled,
        v_total_unresolved,
        v_all_items_complete

    FROM transfer_request_items tri

    CROSS JOIN LATERAL
        get_transfer_request_item_execution_balance(tri.id)
        balance

    WHERE tri.transfer_request_id = p_transfer_request_id;

    IF v_item_count = 0 THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_HAS_NO_ITEMS';
    END IF;

    -- Validate each item independently.
    PERFORM validate_transfer_request_item_execution_balance(tri.id)
    FROM transfer_request_items tri
    WHERE tri.transfer_request_id = p_transfer_request_id;

    IF v_total_unresolved < 0 THEN
        RAISE EXCEPTION 'NEGATIVE_REQUEST_UNRESOLVED_CARGO';
    END IF;

    -- A request is complete only when every requested unit
    -- has been received or explicitly cancelled, and no cargo
    -- remains physically unresolved.
    IF v_all_items_complete
       AND v_total_unresolved = 0
       AND v_total_received > 0 THEN

        IF v_total_cancelled > 0 THEN
            v_new_status := 'partially_fulfilled';
        ELSE
            v_new_status := 'fulfilled';
        END IF;

    ELSIF v_total_unresolved > 0
       OR v_total_received > 0 THEN

        v_new_status := 'in_progress';

    ELSE
        -- Returned, lost or written-off cargo does not count
        -- as delivered. The outstanding request can be executed
        -- again through another shipment.
        v_new_status := 'approved';
    END IF;

    IF v_request.status IS DISTINCT FROM v_new_status THEN
        UPDATE transfer_requests
        SET
            status = v_new_status,

            completed_at =
                CASE
                    WHEN v_new_status IN (
                        'fulfilled',
                        'partially_fulfilled'
                    )
                    THEN COALESCE(completed_at, NOW())
                    ELSE NULL
                END,

            updated_at = NOW()

        WHERE id = p_transfer_request_id;
    END IF;

    RETURN v_new_status;
END;
$$;


-- =========================================================
-- 5. RECALCULATE AFTER CARGO OPERATIONS
-- =========================================================

CREATE OR REPLACE FUNCTION trigger_recalculate_request_after_cargo_operation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_request_id UUID;
BEGIN
    SELECT trs.transfer_request_id
    INTO v_request_id
    FROM shipment_items si
    JOIN transfer_request_sources trs
        ON trs.id = si.transfer_request_source_id
    WHERE si.id = NEW.shipment_item_id;

    IF v_request_id IS NULL THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    PERFORM recalculate_transfer_request_status(
        v_request_id
    );

    RETURN NEW;
END;
$$;


DROP TRIGGER IF EXISTS
    recalculate_request_after_cargo_operation
ON shipment_cargo_operations;

CREATE TRIGGER recalculate_request_after_cargo_operation
AFTER INSERT
ON shipment_cargo_operations
FOR EACH ROW
EXECUTE FUNCTION trigger_recalculate_request_after_cargo_operation();


-- =========================================================
-- 6. RECALCULATE AFTER REQUEST ITEM QUANTITY CHANGES
-- =========================================================

CREATE OR REPLACE FUNCTION trigger_recalculate_request_after_item_quantity_change()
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

DROP TRIGGER IF EXISTS
    transfer_request_recalculate_after_quantity_change
ON transfer_request_items;

DROP TRIGGER IF EXISTS
    recalculate_request_after_item_quantity_change
ON transfer_request_items;

CREATE TRIGGER recalculate_request_after_item_quantity_change
AFTER UPDATE OF requested_quantity, cancelled_quantity
ON transfer_request_items
FOR EACH ROW
WHEN (
    OLD.requested_quantity IS DISTINCT FROM NEW.requested_quantity
    OR OLD.cancelled_quantity IS DISTINCT FROM NEW.cancelled_quantity
)
EXECUTE FUNCTION trigger_recalculate_request_after_item_quantity_change();


-- =========================================================
-- 7. PER-ITEM EXECUTION STATUS VIEW
-- =========================================================

CREATE OR REPLACE VIEW v_transfer_request_item_execution_status AS
SELECT
    tri.id AS transfer_request_item_id,
    tri.transfer_request_id,
    tri.product_id,

    balance.requested_quantity,
    balance.cancelled_quantity,
    balance.received_quantity,
    balance.loaded_quantity,
    balance.unloaded_before_departure_quantity,
    balance.returned_quantity,
    balance.lost_quantity,
    balance.written_off_quantity,
    balance.unresolved_quantity,

    GREATEST(
        balance.requested_quantity
        - balance.cancelled_quantity
        - balance.received_quantity,
        0
    ) AS outstanding_quantity,

    CASE
        WHEN balance.received_quantity
             + balance.cancelled_quantity
             = balance.requested_quantity
             AND balance.unresolved_quantity = 0
             AND balance.received_quantity = 0
            THEN 'cancelled'

        WHEN balance.received_quantity
             + balance.cancelled_quantity
             = balance.requested_quantity
             AND balance.unresolved_quantity = 0
             AND balance.cancelled_quantity > 0
            THEN 'partially_fulfilled'

        WHEN balance.received_quantity
             = balance.requested_quantity
             AND balance.unresolved_quantity = 0
            THEN 'fulfilled'

        WHEN balance.unresolved_quantity > 0
             OR balance.received_quantity > 0
            THEN 'in_progress'

        WHEN tr.status IN ('draft', 'pending')
            THEN 'not_started'

        ELSE 'approved'
    END AS execution_status

FROM transfer_request_items tri

JOIN transfer_requests tr
    ON tr.id = tri.transfer_request_id

CROSS JOIN LATERAL
    get_transfer_request_item_execution_balance(tri.id)
    balance;


-- =========================================================
-- 8. REMOVE OBSOLETE MOVEMENT-BASED RECALCULATION TRIGGERS
-- =========================================================

DROP TRIGGER IF EXISTS
    transfer_request_recalculate_after_receipt
ON shipment_receipt_movements;

DROP TRIGGER IF EXISTS
    transfer_request_recalculate_after_loading
ON shipment_loading_movements;

DROP TRIGGER IF EXISTS
    recalculate_request_after_receipt
ON shipment_receipt_movements;

DROP TRIGGER IF EXISTS
    recalculate_request_after_loading
ON shipment_loading_movements;


-- =========================================================
-- 9. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.get_transfer_request_item_execution_balance(uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION 'REQUEST_ITEM_BALANCE_FUNCTION_MISSING';
    END IF;

    IF to_regprocedure(
        'public.validate_transfer_request_item_execution_balance(uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION 'REQUEST_ITEM_VALIDATION_FUNCTION_MISSING';
    END IF;

    IF to_regprocedure(
        'public.recalculate_transfer_request_status(uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION 'REQUEST_STATUS_RECALCULATION_FUNCTION_MISSING';
    END IF;

    IF to_regclass(
        'public.v_transfer_request_item_execution_status'
    ) IS NULL THEN
        RAISE EXCEPTION 'REQUEST_ITEM_EXECUTION_STATUS_VIEW_MISSING';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_trigger t
        JOIN pg_class c
            ON c.oid = t.tgrelid
        JOIN pg_namespace n
            ON n.oid = c.relnamespace
        WHERE t.tgname = 'trg_00_transfer_request_cargo_lock'
          AND c.relname = 'shipment_cargo_operations'
          AND n.nspname = 'public'
          AND NOT t.tgisinternal
    ) THEN
        RAISE EXCEPTION 'REQUEST_CARGO_LOCK_TRIGGER_MISSING';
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
        RAISE EXCEPTION 'REQUEST_CARGO_RECALCULATION_TRIGGER_MISSING';
    END IF;
END;
$$;
