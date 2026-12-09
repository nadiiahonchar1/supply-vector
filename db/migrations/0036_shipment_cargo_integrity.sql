
BEGIN;

-- =========================================================
-- 1. CANONICAL PHYSICAL CARGO BALANCE
-- =========================================================

CREATE OR REPLACE FUNCTION get_shipment_item_physical_cargo_balance(
    p_shipment_item_id UUID
)
RETURNS TABLE (
    planned_quantity BIGINT,
    loaded_quantity BIGINT,
    unloaded_before_departure_quantity BIGINT,
    received_quantity BIGINT,
    returned_quantity BIGINT,
    lost_quantity BIGINT,
    written_off_quantity BIGINT,
    responsibility_transferred_quantity BIGINT,
    unresolved_quantity BIGINT,
    remaining_to_load BIGINT
)
LANGUAGE sql
STABLE
AS $$
    SELECT
        si.planned_quantity::BIGINT,

        COALESCE(c.loaded_quantity, 0)::BIGINT,
        COALESCE(c.unloaded_quantity, 0)::BIGINT,
        COALESCE(c.received_quantity, 0)::BIGINT,
        COALESCE(c.returned_quantity, 0)::BIGINT,
        COALESCE(c.lost_quantity, 0)::BIGINT,
        COALESCE(c.written_off_quantity, 0)::BIGINT,
        COALESCE(c.transferred_quantity, 0)::BIGINT,

        (
            COALESCE(c.loaded_quantity, 0)
            - COALESCE(c.unloaded_quantity, 0)
            - COALESCE(c.received_quantity, 0)
            - COALESCE(c.returned_quantity, 0)
            - COALESCE(c.lost_quantity, 0)
            - COALESCE(c.written_off_quantity, 0)
        )::BIGINT,

        (
            si.planned_quantity
            - COALESCE(c.loaded_quantity, 0)
            + COALESCE(c.unloaded_quantity, 0)
        )::BIGINT

    FROM shipment_items si

    LEFT JOIN LATERAL (
        SELECT
            SUM(quantity) FILTER (
                WHERE operation_type = 'load'
            ) AS loaded_quantity,

            SUM(quantity) FILTER (
                WHERE operation_type = 'unload_before_departure'
            ) AS unloaded_quantity,

            SUM(quantity) FILTER (
                WHERE operation_type = 'receive'
            ) AS received_quantity,

            SUM(quantity) FILTER (
                WHERE operation_type = 'return'
            ) AS returned_quantity,

            SUM(quantity) FILTER (
                WHERE operation_type = 'loss'
            ) AS lost_quantity,

            SUM(quantity) FILTER (
                WHERE operation_type = 'writeoff'
            ) AS written_off_quantity,

            SUM(quantity) FILTER (
                WHERE operation_type = 'responsibility_transfer'
            ) AS transferred_quantity

        FROM shipment_cargo_operations
        WHERE shipment_item_id = si.id
    ) c ON TRUE

    WHERE si.id = p_shipment_item_id;
$$;


-- =========================================================
-- 2. ASSERT PHYSICAL CARGO BALANCE
-- =========================================================

CREATE OR REPLACE FUNCTION assert_shipment_item_cargo_balance(
    p_shipment_item_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_balance RECORD;
    v_resolved_quantity BIGINT;
BEGIN
    SELECT *
    INTO v_balance
    FROM get_shipment_item_physical_cargo_balance(
        p_shipment_item_id
    );

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    IF v_balance.planned_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_PLANNED_QUANTITY';
    END IF;

    IF v_balance.loaded_quantity < 0
       OR v_balance.unloaded_before_departure_quantity < 0
       OR v_balance.received_quantity < 0
       OR v_balance.returned_quantity < 0
       OR v_balance.lost_quantity < 0
       OR v_balance.written_off_quantity < 0
       OR v_balance.responsibility_transferred_quantity < 0 THEN
        RAISE EXCEPTION 'NEGATIVE_CARGO_OPERATION_BALANCE';
    END IF;

    IF v_balance.unloaded_before_departure_quantity
       > v_balance.loaded_quantity THEN
        RAISE EXCEPTION 'UNLOADED_QUANTITY_EXCEEDS_LOADED';
    END IF;

    IF v_balance.loaded_quantity >
       v_balance.planned_quantity
       + v_balance.unloaded_before_departure_quantity THEN
        RAISE EXCEPTION 'LOADED_QUANTITY_EXCEEDS_PLAN';
    END IF;

    v_resolved_quantity :=
        v_balance.received_quantity
        + v_balance.returned_quantity
        + v_balance.lost_quantity
        + v_balance.written_off_quantity;

    IF v_resolved_quantity >
       v_balance.loaded_quantity
       - v_balance.unloaded_before_departure_quantity THEN
        RAISE EXCEPTION 'CARGO_RESOLUTION_EXCEEDS_LOADED_BALANCE';
    END IF;

    IF v_balance.unresolved_quantity < 0 THEN
        RAISE EXCEPTION 'NEGATIVE_UNRESOLVED_CARGO_BALANCE';
    END IF;

    IF v_balance.remaining_to_load < 0 THEN
        RAISE EXCEPTION 'NEGATIVE_REMAINING_TO_LOAD';
    END IF;
END;
$$;


-- =========================================================
-- 3. LOCK CARGO OPERATION CONTEXT
-- =========================================================

CREATE OR REPLACE FUNCTION lock_shipment_cargo_operation_context(
    p_shipment_item_id UUID
)
RETURNS TABLE (
    request_id UUID,
    request_item_id UUID,
    source_id UUID,
    trip_id UUID,
    shipment_id UUID,
    shipment_status TEXT,
    trip_status TEXT,
    planned_quantity INTEGER
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_ref RECORD;
    v_request RECORD;
    v_request_item RECORD;
    v_source RECORD;
    v_trip RECORD;
    v_shipment RECORD;
    v_shipment_item RECORD;
BEGIN
    -- Discover identifiers without acquiring row locks.
    SELECT
        s.transfer_request_id,
        trs.transfer_request_item_id,
        trs.id AS source_id,
        s.trip_id,
        s.id AS shipment_id,
        si.id AS shipment_item_id
    INTO v_ref
    FROM shipment_items si
    JOIN shipments s
        ON s.id = si.shipment_id
    JOIN transfer_request_sources trs
        ON trs.id = si.transfer_request_source_id
    WHERE si.id = p_shipment_item_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    -- 1. Transfer request.
    SELECT tr.id
    INTO v_request
    FROM transfer_requests tr
    WHERE tr.id = v_ref.transfer_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    -- 2. Transfer request item.
    SELECT tri.id
    INTO v_request_item
    FROM transfer_request_items tri
    WHERE tri.id = v_ref.transfer_request_item_id
      AND tri.transfer_request_id = v_request.id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;

    -- 3. Source allocation.
    SELECT trs.id
    INTO v_source
    FROM transfer_request_sources trs
    WHERE trs.id = v_ref.source_id
      AND trs.transfer_request_id = v_request.id
      AND trs.transfer_request_item_id = v_request_item.id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    -- 4. Trip must be locked before shipment.
    IF v_ref.trip_id IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_NOT_ASSIGNED_TO_TRIP';
    END IF;

    SELECT t.id, t.status
    INTO v_trip
    FROM trips t
    WHERE t.id = v_ref.trip_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_NOT_FOUND';
    END IF;

    -- 5. Shipment.
    SELECT s.id, s.status
    INTO v_shipment
    FROM shipments s
    WHERE s.id = v_ref.shipment_id
      AND s.transfer_request_id = v_request.id
      AND s.trip_id = v_trip.id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_NOT_FOUND_OR_CHANGED';
    END IF;

    -- 6. Shipment item.
    SELECT si.id, si.planned_quantity
    INTO v_shipment_item
    FROM shipment_items si
    WHERE si.id = p_shipment_item_id
      AND si.shipment_id = v_shipment.id
      AND si.transfer_request_source_id = v_source.id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND_OR_CHANGED';
    END IF;

    RETURN QUERY
    SELECT
        v_request.id,
        v_request_item.id,
        v_source.id,
        v_trip.id,
        v_shipment.id,
        v_shipment.status,
        v_trip.status,
        v_shipment_item.planned_quantity;
END;
$$;


-- =========================================================
-- 4. VALIDATE CARGO OPERATION CAPACITY
-- =========================================================

CREATE OR REPLACE FUNCTION validate_shipment_cargo_operation_capacity()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_context RECORD;
    v_balance RECORD;

    v_resolved_quantity BIGINT;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'CARGO_OPERATIONS_ARE_IMMUTABLE';
    END IF;

    IF NEW.quantity IS NULL OR NEW.quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_CARGO_OPERATION_QUANTITY';
    END IF;

    IF NEW.operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    SELECT *
    INTO v_context
    FROM lock_shipment_cargo_operation_context(
        NEW.shipment_item_id
    );

    SELECT *
    INTO v_balance
    FROM get_shipment_item_physical_cargo_balance(
        NEW.shipment_item_id
    );

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    v_resolved_quantity :=
        v_balance.received_quantity
        + v_balance.returned_quantity
        + v_balance.lost_quantity
        + v_balance.written_off_quantity;

    -- Existing history must already be internally consistent.
    PERFORM assert_shipment_item_cargo_balance(
        NEW.shipment_item_id
    );

    -- -----------------------------------------------------
    -- Loading
    -- -----------------------------------------------------

    IF NEW.operation_type = 'load' THEN

        IF v_context.shipment_status <> 'pending' THEN
            RAISE EXCEPTION 'SHIPMENT_NOT_PENDING';
        END IF;

        IF v_context.trip_status NOT IN ('planned', 'ready') THEN
            RAISE EXCEPTION 'TRIP_NOT_AVAILABLE_FOR_LOADING';
        END IF;

        IF v_balance.loaded_quantity + NEW.quantity >
           v_balance.planned_quantity
           + v_balance.unloaded_before_departure_quantity THEN
            RAISE EXCEPTION 'LOADING_EXCEEDS_PLANNED_QUANTITY';
        END IF;

    -- -----------------------------------------------------
    -- Unloading before departure
    -- -----------------------------------------------------

    ELSIF NEW.operation_type = 'unload_before_departure' THEN

        IF v_context.shipment_status <> 'pending' THEN
            RAISE EXCEPTION 'SHIPMENT_NOT_PENDING';
        END IF;

        IF v_context.trip_status NOT IN ('planned', 'ready') THEN
            RAISE EXCEPTION 'TRIP_ALREADY_DEPARTED';
        END IF;

        IF v_balance.unloaded_before_departure_quantity
           + NEW.quantity > v_balance.loaded_quantity THEN
            RAISE EXCEPTION 'UNLOADING_EXCEEDS_LOADED_QUANTITY';
        END IF;

    -- -----------------------------------------------------
    -- Receipt
    -- -----------------------------------------------------

    ELSIF NEW.operation_type = 'receive' THEN

        IF v_context.shipment_status <> 'in_transit' THEN
            RAISE EXCEPTION 'SHIPMENT_NOT_IN_TRANSIT';
        END IF;

        IF v_context.trip_status <> 'in_transit' THEN
            RAISE EXCEPTION 'TRIP_NOT_IN_TRANSIT';
        END IF;

        IF NEW.quantity > v_balance.unresolved_quantity THEN
            RAISE EXCEPTION 'RECEIPT_EXCEEDS_UNRESOLVED_CARGO';
        END IF;

    -- -----------------------------------------------------
    -- Return, loss and write-off
    -- -----------------------------------------------------

    ELSIF NEW.operation_type IN ('return', 'loss', 'writeoff') THEN

        IF v_context.shipment_status <> 'in_transit' THEN
            RAISE EXCEPTION 'SHIPMENT_NOT_IN_TRANSIT';
        END IF;

        IF v_context.trip_status <> 'in_transit' THEN
            RAISE EXCEPTION 'TRIP_NOT_IN_TRANSIT';
        END IF;

        IF NEW.quantity > v_balance.unresolved_quantity THEN
            RAISE EXCEPTION 'RESOLUTION_EXCEEDS_UNRESOLVED_CARGO';
        END IF;

    -- -----------------------------------------------------
    -- Responsibility transfer
    -- -----------------------------------------------------

    ELSIF NEW.operation_type = 'responsibility_transfer' THEN

        IF v_context.shipment_status <> 'in_transit' THEN
            RAISE EXCEPTION 'SHIPMENT_NOT_IN_TRANSIT';
        END IF;

        IF v_context.trip_status <> 'in_transit' THEN
            RAISE EXCEPTION 'TRIP_NOT_IN_TRANSIT';
        END IF;

        IF NEW.quantity > v_balance.unresolved_quantity THEN
            RAISE EXCEPTION 'TRANSFER_EXCEEDS_UNRESOLVED_CARGO';
        END IF;

    ELSE
        RAISE EXCEPTION 'UNSUPPORTED_CARGO_OPERATION_TYPE';
    END IF;

    RETURN NEW;
END;
$$;


DROP TRIGGER IF EXISTS shipment_cargo_operation_capacity_guard
ON shipment_cargo_operations;

CREATE TRIGGER shipment_cargo_operation_capacity_guard
BEFORE INSERT
ON shipment_cargo_operations
FOR EACH ROW
EXECUTE FUNCTION validate_shipment_cargo_operation_capacity();


-- =========================================================
-- 5. IMMUTABLE CARGO OPERATIONS
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_cargo_operation_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'CARGO_OPERATIONS_ARE_IMMUTABLE';
END;
$$;


DROP TRIGGER IF EXISTS shipment_cargo_operations_immutable
ON shipment_cargo_operations;

DROP TRIGGER IF EXISTS trg_shipment_cargo_operations_immutable
ON shipment_cargo_operations;

CREATE TRIGGER shipment_cargo_operations_immutable
BEFORE UPDATE OR DELETE
ON shipment_cargo_operations
FOR EACH ROW
EXECUTE FUNCTION prevent_cargo_operation_mutation();


-- =========================================================
-- 6. PROTECT SHIPMENT ITEM PHYSICAL HISTORY
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_shipment_item_physical_history_change()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.shipment_id IS DISTINCT FROM OLD.shipment_id
       OR NEW.transfer_request_source_id
            IS DISTINCT FROM OLD.transfer_request_source_id
       OR NEW.product_id IS DISTINCT FROM OLD.product_id
       OR NEW.planned_quantity
            IS DISTINCT FROM OLD.planned_quantity THEN

        IF EXISTS (
            SELECT 1
            FROM shipment_cargo_operations
            WHERE shipment_item_id = OLD.id
        ) THEN
            RAISE EXCEPTION 'SHIPMENT_ITEM_HAS_PHYSICAL_HISTORY';
        END IF;

    END IF;

    RETURN NEW;
END;
$$;


DROP TRIGGER IF EXISTS shipment_item_physical_history_guard
ON shipment_items;

CREATE TRIGGER shipment_item_physical_history_guard
BEFORE UPDATE
ON shipment_items
FOR EACH ROW
EXECUTE FUNCTION prevent_shipment_item_physical_history_change();


-- =========================================================
-- 7. ASSERT COMPLETE SHIPMENT CARGO INTEGRITY
-- =========================================================

CREATE OR REPLACE FUNCTION assert_shipment_cargo_integrity(
    p_shipment_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_item RECORD;
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM shipments
        WHERE id = p_shipment_id
    ) THEN
        RAISE EXCEPTION 'SHIPMENT_NOT_FOUND';
    END IF;

    FOR v_item IN
        SELECT id
        FROM shipment_items
        WHERE shipment_id = p_shipment_id
        ORDER BY id
    LOOP
        PERFORM assert_shipment_item_cargo_balance(
            v_item.id
        );
    END LOOP;
END;
$$;


-- =========================================================
-- 8. PREVENT TRIP COMPLETION WITH UNRESOLVED CARGO
-- =========================================================

CREATE OR REPLACE FUNCTION validate_trip_cargo_before_terminal_status()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_shipment RECORD;
    v_balance RECORD;
BEGIN
    IF NEW.status NOT IN ('delivered', 'cancelled')
       OR OLD.status IS NOT DISTINCT FROM NEW.status THEN
        RETURN NEW;
    END IF;

    -- The trip row is already locked by the UPDATE.
    -- Cargo-operation inserts lock the trip before shipment,
    -- so they cannot pass this transition concurrently.
    FOR v_shipment IN
        SELECT id
        FROM shipments
        WHERE trip_id = NEW.id
        ORDER BY id
    LOOP
        PERFORM assert_shipment_cargo_integrity(
            v_shipment.id
        );

        FOR v_balance IN
            SELECT b.unresolved_quantity
            FROM shipment_items si
            CROSS JOIN LATERAL
                get_shipment_item_physical_cargo_balance(si.id) b
            WHERE si.shipment_id = v_shipment.id
        LOOP
            IF v_balance.unresolved_quantity <> 0 THEN
                RAISE EXCEPTION
                    'TRIP_HAS_UNRESOLVED_PHYSICAL_CARGO';
            END IF;
        END LOOP;
    END LOOP;

    RETURN NEW;
END;
$$;


DROP TRIGGER IF EXISTS trip_cargo_completion_guard
ON trips;

DROP TRIGGER IF EXISTS trip_cargo_terminal_status_guard
ON trips;

CREATE TRIGGER trip_cargo_terminal_status_guard
BEFORE UPDATE OF status
ON trips
FOR EACH ROW
EXECUTE FUNCTION validate_trip_cargo_before_terminal_status();


-- =========================================================
-- 9. SHIPMENT CARGO BALANCE VIEW
-- =========================================================

CREATE OR REPLACE VIEW v_shipment_cargo_balance AS
SELECT
    -- Preserve the exact existing column order and names
    -- from migration 0028.
    s.id AS shipment_id,
    s.shipment_number,
    s.status AS shipment_status,

    si.id AS shipment_item_id,
    si.product_id,
    si.planned_quantity,

    balance.loaded_quantity,
    balance.unloaded_before_departure_quantity,
    balance.received_quantity,
    balance.returned_quantity,
    balance.lost_quantity,
    balance.written_off_quantity,

    balance.responsibility_transferred_quantity
        AS transferred_quantity,

    balance.unresolved_quantity,
    balance.remaining_to_load,

    -- New columns are appended to preserve compatibility.
    s.trip_id,

    balance.responsibility_transferred_quantity

FROM shipments s

JOIN shipment_items si
    ON si.shipment_id = s.id

CROSS JOIN LATERAL
    get_shipment_item_physical_cargo_balance(si.id) balance;


-- =========================================================
-- 10. UNRESOLVED PHYSICAL CARGO VIEW
-- =========================================================

CREATE OR REPLACE VIEW v_unresolved_physical_shipment_cargo AS
SELECT
    shipment_id,
    shipment_number,
    shipment_status,
    trip_id,

    shipment_item_id,
    product_id,
    planned_quantity,

    loaded_quantity,
    unloaded_before_departure_quantity,

    received_quantity,
    returned_quantity,
    lost_quantity,
    written_off_quantity,

    responsibility_transferred_quantity,
    unresolved_quantity

FROM v_shipment_cargo_balance

WHERE unresolved_quantity > 0;


COMMIT;
