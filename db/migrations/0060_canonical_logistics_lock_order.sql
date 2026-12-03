-- =========================================================
-- 1. CONSUME INVENTORY RESERVATION
-- =========================================================

CREATE OR REPLACE FUNCTION consume_inventory_reservation(
    p_reservation_id UUID,
    p_quantity INTEGER,
    p_shipment_item_id UUID,
    p_user_id UUID,
    p_operation_key UUID
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_reservation RECORD;
    v_inventory RECORD;
    v_source RECORD;
    v_request RECORD;
    v_shipment RECORD;
    v_trip RECORD;
    v_existing RECORD;

    v_storage_point_status storage_points.status%TYPE;

    v_remaining_reserved INTEGER;
    v_loaded_quantity INTEGER;
    v_quantity_before INTEGER;

    v_inventory_id UUID;
    v_source_id UUID;
    v_request_id UUID;
BEGIN
  
    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;

    IF p_operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'ACTOR_REQUIRED';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    SELECT *
    INTO v_existing
    FROM inventory_reservation_movements
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.movement_type <> 'consume'
           OR v_existing.quantity <> p_quantity
           OR v_existing.reference_type <> 'shipment_item'
           OR v_existing.reference_id <> p_shipment_item_id
           OR v_existing.reservation_id <> p_reservation_id
           OR v_existing.created_by <> p_user_id THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.reservation_id;
    END IF;

    SELECT
        ir.inventory_id,
        ir.transfer_request_source_id
    INTO
        v_inventory_id,
        v_source_id
    FROM inventory_reservations ir
    WHERE ir.id = p_reservation_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RESERVATION_NOT_FOUND';
    END IF;

    SELECT tri.transfer_request_id
    INTO v_request_id
    FROM transfer_request_sources trs
    JOIN transfer_request_items tri
        ON tri.id = trs.transfer_request_item_id
    WHERE trs.id = v_source_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    SELECT *
    INTO v_request
    FROM transfer_requests
    WHERE id = v_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    SELECT
        trs.id,
        trs.source_storage_point_id,
        trs.closure_block_id,
        trs.closure_inspection_id,
        trs.is_active,
        tri.product_id,
        tri.transfer_request_id
    INTO v_source
    FROM transfer_request_sources trs
    JOIN transfer_request_items tri
        ON tri.id = trs.transfer_request_item_id
    WHERE trs.id = v_source_id
    FOR UPDATE OF trs, tri;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    IF NOT v_source.is_active THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_INACTIVE';
    END IF;

    IF v_source.transfer_request_id <> v_request.id THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_MISMATCH';
    END IF;

    SELECT
        si.id,
        si.shipment_id,
        si.transfer_request_source_id,
        si.product_id,
        si.planned_quantity,
        s.status AS shipment_status,
        s.source_storage_point_id,
        s.trip_id
    INTO v_shipment
    FROM shipment_items si
    JOIN shipments s
        ON s.id = si.shipment_id
    WHERE si.id = p_shipment_item_id
    FOR UPDATE OF si, s;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    IF v_shipment.transfer_request_source_id <> v_source.id THEN
        RAISE EXCEPTION 'SHIPMENT_RESERVATION_SOURCE_MISMATCH';
    END IF;

    IF v_shipment.product_id <> v_source.product_id THEN
        RAISE EXCEPTION 'SHIPMENT_PRODUCT_MISMATCH';
    END IF;

    IF v_shipment.source_storage_point_id
       <> v_source.source_storage_point_id THEN
        RAISE EXCEPTION 'SHIPMENT_SOURCE_MISMATCH';
    END IF;

    IF v_shipment.shipment_status <> 'pending' THEN
        RAISE EXCEPTION 'SHIPMENT_NOT_READY_FOR_LOADING';
    END IF;

    IF v_shipment.trip_id IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_TRIP_REQUIRED';
    END IF;

    SELECT *
    INTO v_trip
    FROM trips
    WHERE id = v_shipment.trip_id
    FOR UPDATE;

    IF NOT FOUND OR v_trip.status <> 'ready' THEN
        RAISE EXCEPTION 'TRIP_NOT_READY_FOR_LOADING';
    END IF;

    SELECT sp.status
    INTO v_storage_point_status
    FROM storage_points sp
    WHERE sp.id = v_source.source_storage_point_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'STORAGE_POINT_NOT_FOUND';
    END IF;

    SELECT
        i.*,
        v_storage_point_status AS storage_point_status
    INTO v_inventory
    FROM inventory i
    WHERE i.id = v_inventory_id
    FOR UPDATE OF i;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
    END IF;

    IF v_inventory.storage_point_id
       <> v_source.source_storage_point_id THEN
        RAISE EXCEPTION 'SHIPMENT_SOURCE_MISMATCH';
    END IF;

    IF v_inventory.product_id <> v_source.product_id THEN
        RAISE EXCEPTION 'SHIPMENT_PRODUCT_MISMATCH';
    END IF;

    SELECT *
    INTO v_reservation
    FROM inventory_reservations
    WHERE id = p_reservation_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RESERVATION_NOT_FOUND';
    END IF;

    IF v_reservation.inventory_id <> v_inventory.id
       OR v_reservation.transfer_request_source_id <> v_source.id THEN
        RAISE EXCEPTION 'RESERVATION_SOURCE_MISMATCH';
    END IF;

    IF v_inventory.storage_point_status = 'closed' THEN

        IF v_request.request_type <> 'closure_salvage'
           OR v_request.storage_point_closure_id IS NULL
           OR v_source.closure_block_id IS NULL
           OR v_source.closure_inspection_id IS NULL THEN
            RAISE EXCEPTION 'STORAGE_POINT_CLOSED';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM storage_point_closure_blocks cb
            JOIN storage_point_closure_cycles cc
                ON cc.id = cb.closure_cycle_id
            WHERE cb.id = v_source.closure_block_id
              AND cb.closure_id = v_request.storage_point_closure_id
              AND cb.storage_point_id = v_inventory.storage_point_id
              AND cb.product_id = v_inventory.product_id
              AND cc.reopened_at IS NULL
        ) THEN
            RAISE EXCEPTION 'INVALID_CLOSURE_BLOCK_SOURCE';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM storage_point_closure_inspections ci
            JOIN storage_point_closure_blocks cb
                ON cb.id = ci.closure_block_id
            JOIN storage_point_closure_cycles cc
                ON cc.id = cb.closure_cycle_id
            WHERE ci.id = v_source.closure_inspection_id
              AND ci.closure_block_id = v_source.closure_block_id
              AND ci.closure_cycle_id = cb.closure_cycle_id
              AND ci.suitable_quantity > 0
              AND cc.reopened_at IS NULL
        ) THEN
            RAISE EXCEPTION 'INVALID_CLOSURE_INSPECTION_SOURCE';
        END IF;

    ELSIF v_request.request_type = 'closure_salvage' THEN
        RAISE EXCEPTION 'CLOSURE_SOURCE_NOT_CLOSED';
    END IF;

    v_remaining_reserved :=
        v_reservation.reserved_quantity
        - v_reservation.consumed_quantity
        - v_reservation.released_quantity;

    IF v_remaining_reserved < p_quantity THEN
        RAISE EXCEPTION 'INSUFFICIENT_REMAINING_RESERVATION';
    END IF;

    SELECT COALESCE(SUM(sco.quantity), 0)
    INTO v_loaded_quantity
    FROM shipment_cargo_operations sco
    WHERE sco.shipment_item_id = p_shipment_item_id
      AND sco.operation_type = 'load';

    IF v_loaded_quantity + p_quantity > v_shipment.planned_quantity THEN
        RAISE EXCEPTION 'LOADING_EXCEEDS_PLANNED_QUANTITY';
    END IF;

    IF v_inventory.quantity < p_quantity
       OR v_inventory.reserved_quantity < p_quantity THEN
        RAISE EXCEPTION 'INVENTORY_RESERVATION_BALANCE_MISMATCH';
    END IF;

    v_quantity_before := v_inventory.quantity;

    UPDATE inventory
    SET
        quantity = quantity - p_quantity,
        reserved_quantity = reserved_quantity - p_quantity,
        updated_at = NOW()
    WHERE id = v_inventory.id;

    UPDATE inventory_reservations
    SET
        consumed_quantity = consumed_quantity + p_quantity,
        updated_at = NOW()
    WHERE id = p_reservation_id;

    INSERT INTO inventory_movements (
        inventory_id,
        movement_type,
        quantity,
        quantity_before,
        quantity_after,
        reference_type,
        reference_id,
        reason,
        created_by
    )
    VALUES (
        v_inventory.id,
        'shipment_load',
        p_quantity,
        v_quantity_before,
        v_quantity_before - p_quantity,
        'shipment_item',
        p_shipment_item_id,
        'Physical loading of shipment cargo',
        p_user_id
    );

    INSERT INTO inventory_reservation_movements (
        reservation_id,
        movement_type,
        quantity,
        reference_type,
        reference_id,
        reason,
        created_by,
        operation_key
    )
    VALUES (
        p_reservation_id,
        'consume',
        p_quantity,
        'shipment_item',
        p_shipment_item_id,
        'Reservation consumed during shipment loading',
        p_user_id,
        p_operation_key
    );

    INSERT INTO shipment_cargo_operations (
        shipment_item_id,
        operation_type,
        quantity,
        operation_key,
        performed_by
    )
    VALUES (
        p_shipment_item_id,
        'load',
        p_quantity,
        p_operation_key,
        p_user_id
    );

    RETURN p_reservation_id;
END;
$$;


-- =========================================================
-- 2. VALIDATE CLOSURE SALVAGE DISPOSITION OWNERSHIP
-- =========================================================

CREATE OR REPLACE FUNCTION validate_closure_salvage_disposition()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;
    v_shipment_item RECORD;
BEGIN  
    SELECT
        tr.id,
        tr.request_type,
        tr.status,
        tri.product_id
    INTO v_request
    FROM transfer_request_items tri
    JOIN transfer_requests tr
        ON tr.id = tri.transfer_request_id
    WHERE tri.id = NEW.transfer_request_item_id
    FOR UPDATE OF tr, tri;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;

    SELECT
        si.id,
        si.product_id,
        si.transfer_request_source_id,
        si.shipment_id,
        s.status AS shipment_status,
        trs.transfer_request_item_id,
        trs.transfer_request_id
    INTO v_shipment_item
    FROM shipment_items si
    JOIN shipments s
        ON s.id = si.shipment_id
    JOIN transfer_request_sources trs
        ON trs.id = si.transfer_request_source_id
    WHERE si.id = NEW.shipment_item_id
    FOR UPDATE OF si, s;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    IF v_request.request_type <> 'closure_salvage' THEN
        RAISE EXCEPTION 'NOT_A_CLOSURE_SALVAGE_REQUEST';
    END IF;

    IF v_request.status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_EXECUTABLE';
    END IF;

    IF v_shipment_item.transfer_request_item_id
       IS DISTINCT FROM NEW.transfer_request_item_id THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_ITEM_MISMATCH';
    END IF;

    IF v_shipment_item.transfer_request_id
       IS DISTINCT FROM v_request.id THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_MISMATCH';
    END IF;

    IF v_shipment_item.product_id
       IS DISTINCT FROM v_request.product_id THEN
        RAISE EXCEPTION 'SHIPMENT_PRODUCT_MISMATCH';
    END IF;

    IF v_shipment_item.shipment_status <> 'in_transit' THEN
        RAISE EXCEPTION 'SHIPMENT_NOT_IN_TRANSIT';
    END IF;

    IF NEW.disposition_type = 'return' THEN
        IF NOT EXISTS (
            SELECT 1
            FROM storage_points sp
            WHERE sp.id = NEW.destination_storage_point_id
              AND sp.status <> 'closed'
        ) THEN
            RAISE EXCEPTION 'RETURN_STORAGE_POINT_NOT_AVAILABLE';
        END IF;
    END IF;

    RETURN NEW;
END;
$$;


-- =========================================================
-- 3. VERIFY REQUIRED FUNCTIONS
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.consume_inventory_reservation(uuid,integer,uuid,uuid,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'CONSUME_INVENTORY_RESERVATION_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.validate_closure_salvage_disposition()'
    ) IS NULL THEN
        RAISE EXCEPTION
            'CLOSURE_SALVAGE_DISPOSITION_VALIDATOR_NOT_FOUND';
    END IF;
END;
$$;