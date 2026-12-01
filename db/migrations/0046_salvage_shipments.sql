-- =========================================================
-- 1. VALIDATE SHIPMENT ITEM REQUEST SOURCE
-- =========================================================

CREATE OR REPLACE FUNCTION validate_shipment_transfer_source()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_shipment RECORD;
    v_source RECORD;
    v_reservation RECORD;

    v_assigned_quantity BIGINT;
    v_remaining_reserved BIGINT;
BEGIN
    SELECT
        s.id,
        s.transfer_request_id,
        s.source_storage_point_id,
        s.destination_storage_point_id,
        s.status
    INTO v_shipment
    FROM shipments s
    WHERE s.id = NEW.shipment_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_NOT_FOUND';
    END IF;

    IF v_shipment.status <> 'pending' THEN
        RAISE EXCEPTION 'SHIPMENT_ITEMS_IMMUTABLE_AFTER_DEPARTURE';
    END IF;

    IF NEW.transfer_request_source_id IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_TRANSFER_SOURCE_REQUIRED';
    END IF;

    SELECT
        trs.id,
        trs.transfer_request_item_id,
        trs.source_storage_point_id,
        trs.allocated_quantity,
        trs.is_active,
        trs.closure_block_id,
        trs.closure_inspection_id,

        tri.transfer_request_id,
        tri.product_id,

        tr.request_type,
        tr.storage_point_closure_id,
        tr.destination_storage_point_id,
        tr.status AS request_status
    INTO v_source
    FROM transfer_request_sources trs
    JOIN transfer_request_items tri
        ON tri.id = trs.transfer_request_item_id
    JOIN transfer_requests tr
        ON tr.id = tri.transfer_request_id
    WHERE trs.id = NEW.transfer_request_source_id
    FOR KEY SHARE OF trs, tri, tr;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    IF v_source.transfer_request_id
       <> v_shipment.transfer_request_id THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_SOURCE_MISMATCH';
    END IF;

    IF NOT v_source.is_active THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_INACTIVE';
    END IF;

    IF v_source.request_status NOT IN (
        'approved',
        'in_progress'
    ) THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_EXECUTABLE';
    END IF;

    IF v_source.source_storage_point_id
       <> v_shipment.source_storage_point_id
       OR v_source.destination_storage_point_id
       <> v_shipment.destination_storage_point_id THEN
        RAISE EXCEPTION 'SHIPMENT_STORAGE_POINT_MISMATCH';
    END IF;

    IF v_source.product_id <> NEW.product_id THEN
        RAISE EXCEPTION 'SHIPMENT_PRODUCT_MISMATCH';
    END IF;

    IF NEW.planned_quantity IS NULL
       OR NEW.planned_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_SHIPMENT_QUANTITY';
    END IF;

    IF NEW.planned_quantity > v_source.allocated_quantity THEN
        RAISE EXCEPTION 'SHIPMENT_QUANTITY_EXCEEDS_SOURCE_ALLOCATION';
    END IF;

    IF v_source.request_type = 'standard' THEN

        IF v_source.closure_block_id IS NOT NULL
           OR v_source.closure_inspection_id IS NOT NULL THEN
            RAISE EXCEPTION 'STANDARD_REQUEST_HAS_CLOSURE_SOURCE';
        END IF;

        IF EXISTS (
            SELECT 1
            FROM storage_points sp
            WHERE sp.id = v_source.source_storage_point_id
              AND sp.status = 'closed'
        ) THEN
            RAISE EXCEPTION 'STORAGE_POINT_CLOSED';
        END IF;

    ELSIF v_source.request_type = 'closure_salvage' THEN

        IF v_source.storage_point_closure_id IS NULL
           OR v_source.closure_block_id IS NULL
           OR v_source.closure_inspection_id IS NULL THEN
            RAISE EXCEPTION 'CLOSURE_SALVAGE_SOURCE_REQUIRED';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM storage_points sp
            WHERE sp.id = v_source.source_storage_point_id
              AND sp.status = 'closed'
        ) THEN
            RAISE EXCEPTION 'CLOSURE_SOURCE_NOT_CLOSED';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM storage_points sp
            WHERE sp.id = v_source.destination_storage_point_id
              AND sp.status <> 'closed'
        ) THEN
            RAISE EXCEPTION 'DESTINATION_NOT_AVAILABLE';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM storage_point_closure_blocks cb
            JOIN storage_point_closure_cycles cc
                ON cc.id = cb.closure_cycle_id
            WHERE cb.id = v_source.closure_block_id
              AND cb.closure_id = v_source.storage_point_closure_id
              AND cb.storage_point_id = v_source.source_storage_point_id
              AND cb.product_id = v_source.product_id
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
                ON cc.id = ci.closure_cycle_id
            WHERE ci.id = v_source.closure_inspection_id
              AND ci.closure_block_id = v_source.closure_block_id
              AND ci.closure_cycle_id = cb.closure_cycle_id
              AND ci.suitable_quantity > 0
              AND cc.reopened_at IS NULL
        ) THEN
            RAISE EXCEPTION 'INVALID_CLOSURE_INSPECTION_SOURCE';
        END IF;

    ELSE
        RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_TYPE';
    END IF;

    SELECT
        ir.id,
        ir.inventory_id,
        ir.reserved_quantity,
        ir.consumed_quantity,
        ir.released_quantity,
        i.storage_point_id,
        i.product_id
    INTO v_reservation
    FROM inventory_reservations ir
    JOIN inventory i
        ON i.id = ir.inventory_id
    WHERE ir.transfer_request_source_id = NEW.transfer_request_source_id
    FOR UPDATE OF ir;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RESERVATION_NOT_FOUND';
    END IF;

    IF v_reservation.storage_point_id
       <> v_source.source_storage_point_id
       OR v_reservation.product_id <> v_source.product_id THEN
        RAISE EXCEPTION 'RESERVATION_SOURCE_MISMATCH';
    END IF;

    IF v_reservation.reserved_quantity
       - v_reservation.consumed_quantity
       - v_reservation.released_quantity < 0 THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_BALANCE';
    END IF;
    
    SELECT COALESCE(
        SUM(
            GREATEST(
                si.planned_quantity::BIGINT
                - COALESCE(loaded.loaded_quantity, 0),
                0
            )
        ),
        0
    )
    INTO v_assigned_quantity
    FROM shipment_items si
    JOIN shipments s
        ON s.id = si.shipment_id
    LEFT JOIN LATERAL (
        SELECT COALESCE(SUM(sco.quantity), 0)::BIGINT
            AS loaded_quantity
        FROM shipment_cargo_operations sco
        WHERE sco.shipment_item_id = si.id
          AND sco.operation_type = 'load'
    ) loaded ON TRUE
    WHERE si.transfer_request_source_id = NEW.transfer_request_source_id
      AND s.status <> 'cancelled'
      AND (
          TG_OP = 'INSERT'
          OR si.id <> NEW.id
      );

    v_remaining_reserved :=
        v_reservation.reserved_quantity::BIGINT
        - v_reservation.consumed_quantity::BIGINT
        - v_reservation.released_quantity::BIGINT
        - v_assigned_quantity;

    IF v_remaining_reserved < NEW.planned_quantity THEN
        RAISE EXCEPTION
            'SHIPMENT_QUANTITY_EXCEEDS_UNASSIGNED_RESERVATION';
    END IF;

    RETURN NEW;
END;
$$;


-- =========================================================
-- 2. ENSURE SHIPMENT SOURCE VALIDATION TRIGGER
-- =========================================================

DROP TRIGGER IF EXISTS shipment_transfer_source_validation
ON shipment_items;

CREATE TRIGGER shipment_transfer_source_validation
BEFORE INSERT OR UPDATE OF
    shipment_id,
    transfer_request_source_id,
    product_id,
    planned_quantity
ON shipment_items
FOR EACH ROW
EXECUTE FUNCTION validate_shipment_transfer_source();


-- =========================================================
-- 3. CREATE SHIPMENT FROM A TRANSFER REQUEST
-- =========================================================

CREATE OR REPLACE FUNCTION create_transfer_shipment(
    p_request_id UUID,
    p_created_by UUID,
    p_items JSONB
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;
    v_item JSONB;

    v_source_id UUID;
    v_quantity INTEGER;
    v_numeric_quantity NUMERIC;

    v_shipment_id UUID;
    v_source RECORD;
    v_reservation RECORD;

    v_assigned_quantity BIGINT;
    v_remaining_reserved BIGINT;

    v_source_storage_point_id UUID;

    v_seen_sources UUID[] := ARRAY[]::UUID[];
BEGIN
    IF p_request_id IS NULL
       OR p_created_by IS NULL
       OR p_items IS NULL
       OR jsonb_typeof(p_items) <> 'array'
       OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'INVALID_SHIPMENT_INPUT';
    END IF;

    SELECT
        tr.id,
        tr.status,
        tr.request_type,
        tr.storage_point_closure_id,
        tr.destination_storage_point_id
    INTO v_request
    FROM transfer_requests tr
    WHERE tr.id = p_request_id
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

    IF v_request.request_type NOT IN (
        'standard',
        'closure_salvage'
    ) THEN
        RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_TYPE';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM users u
        WHERE u.id = p_created_by
          AND u.is_active = TRUE
          AND u.deleted_at IS NULL
    ) THEN
        RAISE EXCEPTION 'ACTIVE_USER_REQUIRED';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM storage_points sp
        WHERE sp.id = v_request.destination_storage_point_id
          AND sp.status <> 'closed'
    ) THEN
        RAISE EXCEPTION 'DESTINATION_NOT_AVAILABLE';
    END IF;

    FOR v_item IN
        SELECT value
        FROM jsonb_array_elements(p_items)
    LOOP
        IF jsonb_typeof(v_item) <> 'object'
           OR NOT (v_item ? 'source_id')
           OR NOT (v_item ? 'quantity')
           OR jsonb_typeof(v_item->'source_id') <> 'string'
           OR jsonb_typeof(v_item->'quantity') <> 'number' THEN
            RAISE EXCEPTION 'INVALID_SHIPMENT_ITEM';
        END IF;

        BEGIN
            v_source_id := (v_item->>'source_id')::UUID;
            v_numeric_quantity := (v_item->>'quantity')::NUMERIC;

            IF v_numeric_quantity <> TRUNC(v_numeric_quantity)
               OR v_numeric_quantity <= 0
               OR v_numeric_quantity > 2147483647 THEN
                RAISE EXCEPTION 'INVALID_SHIPMENT_ITEM';
            END IF;

            v_quantity := v_numeric_quantity::INTEGER;

        EXCEPTION
            WHEN invalid_text_representation
              OR numeric_value_out_of_range THEN
                RAISE EXCEPTION 'INVALID_SHIPMENT_ITEM';
        END;

        IF v_source_id IS NULL OR v_quantity IS NULL THEN
            RAISE EXCEPTION 'INVALID_SHIPMENT_ITEM';
        END IF;

        IF v_source_id = ANY(v_seen_sources) THEN
            RAISE EXCEPTION 'DUPLICATE_SHIPMENT_SOURCE';
        END IF;

        v_seen_sources := array_append(
            v_seen_sources,
            v_source_id
        );

        SELECT
            trs.id,
            trs.transfer_request_item_id,
            trs.source_storage_point_id,
            trs.allocated_quantity,
            trs.is_active,
            trs.closure_block_id,
            trs.closure_inspection_id,

            tri.transfer_request_id,
            tri.product_id,

            tr.request_type,
            tr.storage_point_closure_id,
            tr.destination_storage_point_id,
            tr.status AS request_status

        INTO v_source
        FROM transfer_request_sources trs
        JOIN transfer_request_items tri
            ON tri.id = trs.transfer_request_item_id
        JOIN transfer_requests tr
            ON tr.id = tri.transfer_request_id
        WHERE trs.id = v_source_id
        FOR UPDATE OF trs, tri, tr;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
        END IF;

        IF v_source.transfer_request_id <> p_request_id THEN
            RAISE EXCEPTION 'SHIPMENT_REQUEST_SOURCE_MISMATCH';
        END IF;

        IF NOT v_source.is_active THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_INACTIVE';
        END IF;

        IF v_source.request_status NOT IN (
            'approved',
            'in_progress'
        ) THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_EXECUTABLE';
        END IF;

        IF v_source.request_type <> v_request.request_type THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_TYPE_MISMATCH';
        END IF;

        IF v_source.destination_storage_point_id
           <> v_request.destination_storage_point_id THEN
            RAISE EXCEPTION 'SHIPMENT_DESTINATION_MISMATCH';
        END IF;

        IF v_quantity > v_source.allocated_quantity THEN
            RAISE EXCEPTION 'SHIPMENT_QUANTITY_EXCEEDS_SOURCE_ALLOCATION';
        END IF;

        IF v_request.request_type = 'closure_salvage' THEN

            IF v_request.storage_point_closure_id IS NULL
               OR v_source.closure_block_id IS NULL
               OR v_source.closure_inspection_id IS NULL THEN
                RAISE EXCEPTION 'CLOSURE_SALVAGE_SOURCE_REQUIRED';
            END IF;

            IF NOT EXISTS (
                SELECT 1
                FROM storage_point_closure_blocks cb
                JOIN storage_point_closure_cycles cc
                    ON cc.id = cb.closure_cycle_id
                WHERE cb.id = v_source.closure_block_id
                  AND cb.closure_id = v_request.storage_point_closure_id
                  AND cb.storage_point_id = v_source.source_storage_point_id
                  AND cb.product_id = v_source.product_id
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

        ELSIF v_source.closure_block_id IS NOT NULL
           OR v_source.closure_inspection_id IS NOT NULL THEN

            RAISE EXCEPTION 'STANDARD_REQUEST_HAS_CLOSURE_SOURCE';

        END IF;

        IF v_source_storage_point_id IS NULL THEN
            v_source_storage_point_id :=
                v_source.source_storage_point_id;
        ELSIF v_source_storage_point_id
              <> v_source.source_storage_point_id THEN
            RAISE EXCEPTION
                'SHIPMENT_ITEMS_MUST_SHARE_SOURCE_STORAGE_POINT';
        END IF;

        SELECT
            ir.id,
            ir.inventory_id,
            ir.reserved_quantity,
            ir.consumed_quantity,
            ir.released_quantity,
            i.storage_point_id,
            i.product_id
        INTO v_reservation
        FROM inventory_reservations ir
        JOIN inventory i
            ON i.id = ir.inventory_id
        WHERE ir.transfer_request_source_id = v_source_id
        FOR UPDATE OF ir;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'INVENTORY_RESERVATION_NOT_FOUND';
        END IF;

        IF v_reservation.storage_point_id
           <> v_source.source_storage_point_id
           OR v_reservation.product_id <> v_source.product_id THEN
            RAISE EXCEPTION 'RESERVATION_SOURCE_MISMATCH';
        END IF;

        IF v_reservation.reserved_quantity
           - v_reservation.consumed_quantity
           - v_reservation.released_quantity < 0 THEN
            RAISE EXCEPTION 'INVALID_RESERVATION_BALANCE';
        END IF;

        SELECT COALESCE(
            SUM(
                GREATEST(
                    si.planned_quantity::BIGINT
                    - COALESCE(loaded.loaded_quantity, 0),
                    0
                )
            ),
            0
        )
        INTO v_assigned_quantity
        FROM shipment_items si
        JOIN shipments s
            ON s.id = si.shipment_id
        LEFT JOIN LATERAL (
            SELECT COALESCE(SUM(sco.quantity), 0)::BIGINT
                AS loaded_quantity
            FROM shipment_cargo_operations sco
            WHERE sco.shipment_item_id = si.id
              AND sco.operation_type = 'load'
        ) loaded ON TRUE
        WHERE si.transfer_request_source_id = v_source_id
          AND s.status <> 'cancelled';

        v_remaining_reserved :=
            v_reservation.reserved_quantity::BIGINT
            - v_reservation.consumed_quantity::BIGINT
            - v_reservation.released_quantity::BIGINT
            - v_assigned_quantity;

        IF v_remaining_reserved < v_quantity THEN
            RAISE EXCEPTION
                'SHIPMENT_QUANTITY_EXCEEDS_UNASSIGNED_RESERVATION';
        END IF;

    END LOOP;

    INSERT INTO shipments (
        transfer_request_id,
        source_storage_point_id,
        destination_storage_point_id,
        status,
        created_by
    )
    VALUES (
        p_request_id,
        v_source_storage_point_id,
        v_request.destination_storage_point_id,
        'pending',
        p_created_by
    )
    RETURNING id INTO v_shipment_id;

    FOR v_item IN
        SELECT value
        FROM jsonb_array_elements(p_items)
    LOOP
        v_source_id := (v_item->>'source_id')::UUID;
        v_quantity := (v_item->>'quantity')::INTEGER;

        SELECT tri.product_id
        INTO v_source
        FROM transfer_request_sources trs
        JOIN transfer_request_items tri
            ON tri.id = trs.transfer_request_item_id
        WHERE trs.id = v_source_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
        END IF;

        INSERT INTO shipment_items (
            shipment_id,
            transfer_request_source_id,
            product_id,
            planned_quantity
        )
        VALUES (
            v_shipment_id,
            v_source_id,
            v_source.product_id,
            v_quantity
        );
    END LOOP;

    RETURN v_shipment_id;
END;
$$;


-- =========================================================
-- 4. ALLOW PHYSICAL LOADING FROM CLOSED POINTS ONLY
--    FOR VALID CLOSURE SALVAGE REQUESTS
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
        i.*,
        sp.status AS storage_point_status
    INTO v_inventory
    FROM inventory i
    JOIN storage_points sp
        ON sp.id = i.storage_point_id
    WHERE i.id = v_inventory_id
    FOR UPDATE OF i, sp;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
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

    IF v_shipment.product_id <> v_inventory.product_id
       OR v_source.product_id <> v_inventory.product_id THEN
        RAISE EXCEPTION 'SHIPMENT_PRODUCT_MISMATCH';
    END IF;

    IF v_shipment.source_storage_point_id <> v_inventory.storage_point_id
       OR v_source.source_storage_point_id <> v_inventory.storage_point_id THEN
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