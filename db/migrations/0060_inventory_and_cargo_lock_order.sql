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

    v_remaining_reserved BIGINT;
    v_loaded_quantity BIGINT;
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

    IF v_shipment.product_id <> v_inventory.product_id
       OR v_source.product_id <> v_inventory.product_id THEN
        RAISE EXCEPTION 'SHIPMENT_PRODUCT_MISMATCH';
    END IF;

    IF v_inventory.storage_point_id
       <> v_source.source_storage_point_id THEN
        RAISE EXCEPTION 'SHIPMENT_SOURCE_MISMATCH';
    END IF;

    IF v_shipment.source_storage_point_id
       <> v_inventory.storage_point_id THEN
        RAISE EXCEPTION 'SHIPMENT_SOURCE_MISMATCH';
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
        v_reservation.reserved_quantity::BIGINT
        - v_reservation.consumed_quantity::BIGINT
        - v_reservation.released_quantity::BIGINT;

    IF v_remaining_reserved < p_quantity THEN
        RAISE EXCEPTION 'INSUFFICIENT_REMAINING_RESERVATION';
    END IF;

    SELECT COALESCE(SUM(sco.quantity), 0)::BIGINT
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
        storage_point_id,
        product_id,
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
        v_inventory.storage_point_id,
        v_inventory.product_id,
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
-- 2. RECEIVE SHIPMENT ITEM
-- =========================================================

CREATE OR REPLACE FUNCTION receive_shipment_item(
    p_shipment_item_id UUID,
    p_quantity INTEGER,
    p_user_id UUID,
    p_operation_key UUID,
    p_comment TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_item RECORD;
    v_inventory RECORD;
    v_existing RECORD;
    v_trip RECORD;

    v_loaded_quantity BIGINT;
    v_resolved_quantity BIGINT;
    v_remaining_quantity BIGINT;

    v_quantity_before INTEGER;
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
    FROM shipment_cargo_operations
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.operation_type <> 'receive'
           OR v_existing.shipment_item_id <> p_shipment_item_id
           OR v_existing.quantity <> p_quantity
           OR v_existing.performed_by <> p_user_id
           OR v_existing.comment IS DISTINCT FROM p_comment THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN p_operation_key;
    END IF;

    SELECT
        si.id,
        si.shipment_id,
        si.product_id,
        si.planned_quantity,
        s.status AS shipment_status,
        s.source_storage_point_id,
        s.destination_storage_point_id,
        s.trip_id
    INTO v_item
    FROM shipment_items si
    JOIN shipments s
        ON s.id = si.shipment_id
    WHERE si.id = p_shipment_item_id
    FOR UPDATE OF si, s;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    IF v_item.shipment_status <> 'in_transit' THEN
        RAISE EXCEPTION 'SHIPMENT_NOT_IN_TRANSIT';
    END IF;

    IF v_item.trip_id IS NOT NULL THEN
        SELECT *
        INTO v_trip
        FROM trips
        WHERE id = v_item.trip_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRIP_NOT_FOUND';
        END IF;
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM employees e
        JOIN storage_point_responsibles spr
            ON spr.employee_id = e.id
        WHERE e.user_id = p_user_id
          AND e.is_active = TRUE
          AND spr.storage_point_id = v_item.destination_storage_point_id
          AND spr.valid_from <= CURRENT_DATE
          AND (
              spr.valid_until IS NULL
              OR spr.valid_until >= CURRENT_DATE
          )
    ) THEN
        RAISE EXCEPTION 'DESTINATION_RESPONSIBLE_REQUIRED';
    END IF;

    PERFORM 1
    FROM storage_points
    WHERE id = v_item.destination_storage_point_id
      AND status <> 'closed'
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'DESTINATION_STORAGE_POINT_CLOSED';
    END IF;

    SELECT COALESCE(SUM(quantity), 0)::BIGINT
    INTO v_loaded_quantity
    FROM shipment_cargo_operations
    WHERE shipment_item_id = p_shipment_item_id
      AND operation_type = 'load';

    SELECT COALESCE(SUM(quantity), 0)::BIGINT
    INTO v_resolved_quantity
    FROM shipment_cargo_operations
    WHERE shipment_item_id = p_shipment_item_id
      AND operation_type IN (
          'receive',
          'return',
          'loss',
          'writeoff'
      );

    v_remaining_quantity :=
        v_loaded_quantity - v_resolved_quantity;

    IF v_remaining_quantity < p_quantity THEN
        RAISE EXCEPTION 'RECEIPT_EXCEEDS_UNRESOLVED_CARGO';
    END IF;

    INSERT INTO inventory (
        storage_point_id,
        product_id,
        quantity,
        reserved_quantity,
        blocked_quantity
    )
    VALUES (
        v_item.destination_storage_point_id,
        v_item.product_id,
        0,
        0,
        0
    )
    ON CONFLICT (storage_point_id, product_id)
    DO NOTHING;

    SELECT *
    INTO v_inventory
    FROM inventory
    WHERE storage_point_id = v_item.destination_storage_point_id
      AND product_id = v_item.product_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'DESTINATION_INVENTORY_NOT_FOUND';
    END IF;

    v_quantity_before := v_inventory.quantity;

    UPDATE inventory
    SET
        quantity = quantity + p_quantity,
        updated_at = NOW()
    WHERE id = v_inventory.id;

    INSERT INTO inventory_movements (
        inventory_id,
        storage_point_id,
        product_id,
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
        v_inventory.storage_point_id,
        v_inventory.product_id,
        'shipment_receive',
        p_quantity,
        v_quantity_before,
        v_quantity_before + p_quantity,
        'shipment_item',
        p_shipment_item_id,
        'Physical receipt of shipment cargo',
        p_user_id
    );

    INSERT INTO shipment_cargo_operations (
        shipment_item_id,
        operation_type,
        quantity,
        operation_key,
        comment,
        performed_by
    )
    VALUES (
        p_shipment_item_id,
        'receive',
        p_quantity,
        p_operation_key,
        p_comment,
        p_user_id
    );

    INSERT INTO shipment_events (
        shipment_id,
        event_type,
        description,
        metadata,
        created_by
    )
    VALUES (
        v_item.shipment_id,
        'cargo_received',
        'Shipment cargo physically received',
        jsonb_build_object(
            'shipment_item_id', p_shipment_item_id,
            'quantity', p_quantity,
            'operation_key', p_operation_key
        ),
        p_user_id
    );

    RETURN p_operation_key;
END;
$$;


-- =========================================================
-- 3. RESOLVE SHIPMENT CARGO
-- =========================================================

CREATE OR REPLACE FUNCTION resolve_shipment_cargo(
    p_shipment_item_id UUID,
    p_operation_type TEXT,
    p_quantity INTEGER,
    p_user_id UUID,
    p_operation_key UUID,
    p_reason_code TEXT,
    p_return_storage_point_id UUID DEFAULT NULL,
    p_return_disposition TEXT DEFAULT NULL,
    p_accounting_act_number TEXT DEFAULT NULL,
    p_comment TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_item RECORD;
    v_inventory RECORD;
    v_existing RECORD;
    v_return_point RECORD;
    v_trip RECORD;

    v_loaded_quantity BIGINT;
    v_resolved_quantity BIGINT;
    v_remaining_quantity BIGINT;

    v_quantity_before INTEGER;
    v_block_id UUID;
BEGIN
    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;

    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'ACTOR_REQUIRED';
    END IF;

    IF p_operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    IF p_reason_code IS NULL OR BTRIM(p_reason_code) = '' THEN
        RAISE EXCEPTION 'CARGO_RESOLUTION_REASON_REQUIRED';
    END IF;

    IF p_operation_type NOT IN ('return', 'loss', 'writeoff') THEN
        RAISE EXCEPTION 'INVALID_CARGO_RESOLUTION_TYPE';
    END IF;

    IF p_operation_type = 'return' THEN
        IF p_return_storage_point_id IS NULL THEN
            RAISE EXCEPTION 'RETURN_STORAGE_POINT_REQUIRED';
        END IF;

        IF p_return_disposition NOT IN ('available', 'blocked') THEN
            RAISE EXCEPTION 'INVALID_RETURN_DISPOSITION';
        END IF;
    ELSE
        IF p_return_storage_point_id IS NOT NULL THEN
            RAISE EXCEPTION 'RETURN_STORAGE_POINT_NOT_ALLOWED';
        END IF;

        IF p_return_disposition IS NOT NULL THEN
            RAISE EXCEPTION 'RETURN_DISPOSITION_NOT_ALLOWED';
        END IF;
    END IF;

    IF p_operation_type = 'writeoff' THEN
        IF p_accounting_act_number IS NULL
           OR BTRIM(p_accounting_act_number) = '' THEN
            RAISE EXCEPTION 'WRITEOFF_ACCOUNTING_ACT_REQUIRED';
        END IF;
    ELSE
        IF p_accounting_act_number IS NOT NULL THEN
            RAISE EXCEPTION 'ACCOUNTING_ACT_NOT_ALLOWED';
        END IF;
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    SELECT *
    INTO v_existing
    FROM shipment_cargo_operations
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.shipment_item_id
                IS DISTINCT FROM p_shipment_item_id
           OR v_existing.operation_type
                IS DISTINCT FROM p_operation_type
           OR v_existing.quantity
                IS DISTINCT FROM p_quantity
           OR v_existing.performed_by
                IS DISTINCT FROM p_user_id
           OR v_existing.reason_code
                IS DISTINCT FROM p_reason_code
           OR v_existing.storage_point_id
                IS DISTINCT FROM p_return_storage_point_id
           OR v_existing.accounting_act_number
                IS DISTINCT FROM p_accounting_act_number
           OR v_existing.comment
                IS DISTINCT FROM p_comment THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.id;
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM users u
        JOIN employees e
            ON e.user_id = u.id
        WHERE u.id = p_user_id
          AND u.is_active = TRUE
          AND u.deleted_at IS NULL
          AND e.is_active = TRUE
    ) THEN
        RAISE EXCEPTION 'ACTIVE_EMPLOYEE_REQUIRED';
    END IF;

    SELECT
        si.id,
        si.shipment_id,
        si.product_id,
        si.planned_quantity,
        s.status AS shipment_status,
        s.source_storage_point_id,
        s.destination_storage_point_id,
        s.trip_id
    INTO v_item
    FROM shipment_items si
    JOIN shipments s
        ON s.id = si.shipment_id
    WHERE si.id = p_shipment_item_id
    FOR UPDATE OF si, s;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    IF v_item.shipment_status <> 'in_transit' THEN
        RAISE EXCEPTION 'SHIPMENT_NOT_IN_TRANSIT';
    END IF;

    IF v_item.trip_id IS NOT NULL THEN
        SELECT *
        INTO v_trip
        FROM trips
        WHERE id = v_item.trip_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRIP_NOT_FOUND';
        END IF;
    END IF;

    SELECT
        COALESCE(
            SUM(quantity) FILTER (
                WHERE operation_type = 'load'
            ),
            0
        )::BIGINT,
        COALESCE(
            SUM(quantity) FILTER (
                WHERE operation_type IN (
                    'receive',
                    'return',
                    'loss',
                    'writeoff'
                )
            ),
            0
        )::BIGINT
    INTO
        v_loaded_quantity,
        v_resolved_quantity
    FROM shipment_cargo_operations
    WHERE shipment_item_id = p_shipment_item_id;

    v_remaining_quantity :=
        v_loaded_quantity - v_resolved_quantity;

    IF v_remaining_quantity < p_quantity THEN
        RAISE EXCEPTION 'RESOLUTION_EXCEEDS_UNRESOLVED_CARGO';
    END IF;

    IF p_operation_type = 'return' THEN
        SELECT
            id,
            status
        INTO v_return_point
        FROM storage_points
        WHERE id = p_return_storage_point_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'RETURN_STORAGE_POINT_NOT_FOUND';
        END IF;

        IF v_return_point.status = 'closed' THEN
            RAISE EXCEPTION 'RETURN_STORAGE_POINT_CLOSED';
        END IF;
    END IF;

    IF p_operation_type = 'return' THEN

        INSERT INTO inventory (
            storage_point_id,
            product_id,
            quantity,
            reserved_quantity,
            blocked_quantity
        )
        VALUES (
            p_return_storage_point_id,
            v_item.product_id,
            0,
            0,
            0
        )
        ON CONFLICT (storage_point_id, product_id)
        DO NOTHING;

        SELECT *
        INTO v_inventory
        FROM inventory
        WHERE storage_point_id = p_return_storage_point_id
          AND product_id = v_item.product_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'RETURN_INVENTORY_NOT_FOUND';
        END IF;

        v_quantity_before := v_inventory.quantity;

        UPDATE inventory
        SET
            quantity = quantity + p_quantity,
            blocked_quantity = blocked_quantity
                + CASE
                    WHEN p_return_disposition = 'blocked'
                    THEN p_quantity
                    ELSE 0
                  END,
            updated_at = NOW()
        WHERE id = v_inventory.id;

        INSERT INTO inventory_movements (
            inventory_id,
            storage_point_id,
            product_id,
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
            v_inventory.storage_point_id,
            v_inventory.product_id,
            'shipment_return',
            p_quantity,
            v_quantity_before,
            v_quantity_before + p_quantity,
            'shipment_item',
            p_shipment_item_id,
            p_reason_code,
            p_user_id
        );

        IF p_return_disposition = 'blocked' THEN

            INSERT INTO inventory_blocks (
                inventory_id,
                reason,
                initial_quantity,
                unblocked_quantity,
                created_by
            )
            VALUES (
                v_inventory.id,
                'damage',
                p_quantity,
                0,
                p_user_id
            )
            RETURNING id
            INTO v_block_id;

            INSERT INTO inventory_block_movements (
                block_id,
                movement_type,
                quantity,
                reference_type,
                reference_id,
                reason,
                comment,
                created_by
            )
            VALUES (
                v_block_id,
                'block',
                p_quantity,
                'shipment_item',
                p_shipment_item_id,
                p_reason_code,
                p_comment,
                p_user_id
            );

        END IF;

    END IF;

    INSERT INTO shipment_cargo_operations (
        shipment_item_id,
        operation_type,
        quantity,
        operation_key,
        storage_point_id,
        reason_code,
        comment,
        performed_by,
        accounting_act_number
    )
    VALUES (
        p_shipment_item_id,
        p_operation_type,
        p_quantity,
        p_operation_key,
        p_return_storage_point_id,
        p_reason_code,
        p_comment,
        p_user_id,
        p_accounting_act_number
    )
    RETURNING id
    INTO v_existing;

    INSERT INTO shipment_events (
        shipment_id,
        event_type,
        description,
        metadata,
        created_by
    )
    VALUES (
        v_item.shipment_id,
        'cargo_' || p_operation_type,
        p_reason_code,
        jsonb_build_object(
            'shipment_item_id', p_shipment_item_id,
            'quantity', p_quantity,
            'operation_type', p_operation_type,
            'return_storage_point_id',
                p_return_storage_point_id,
            'return_disposition',
                p_return_disposition,
            'accounting_act_number',
                p_accounting_act_number,
            'operation_key',
                p_operation_key
        ),
        p_user_id
    );

    RETURN v_existing.id;
END;
$$;


-- =========================================================
-- 4. CLOSURE SALVAGE DISPOSITION VALIDATION
-- =========================================================

CREATE OR REPLACE FUNCTION validate_closure_salvage_disposition()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;
    v_request_item RECORD;
    v_source RECORD;
    v_shipment_item RECORD;
    v_trip RECORD;

    v_source_id UUID;
BEGIN

    SELECT si.transfer_request_source_id
    INTO v_source_id
    FROM shipment_items si
    WHERE si.id = NEW.shipment_item_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    SELECT
        tr.id,
        tr.request_type,
        tr.status
    INTO v_request
    FROM transfer_request_items tri
    JOIN transfer_requests tr
        ON tr.id = tri.transfer_request_id
    WHERE tri.id = NEW.transfer_request_item_id
    FOR UPDATE OF tr;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;

    SELECT
        tri.id,
        tri.product_id,
        tri.transfer_request_id
    INTO v_request_item
    FROM transfer_request_items tri
    WHERE tri.id = NEW.transfer_request_item_id
      AND tri.transfer_request_id = v_request.id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;

    IF v_request.request_type <> 'closure_salvage' THEN
        RAISE EXCEPTION 'NOT_A_CLOSURE_SALVAGE_REQUEST';
    END IF;

    IF v_request.status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_EXECUTABLE';
    END IF;

    SELECT
        trs.id,
        trs.transfer_request_item_id,
        tri.transfer_request_id
    INTO v_source
    FROM transfer_request_sources trs
    JOIN transfer_request_items tri
        ON tri.id = trs.transfer_request_item_id
    WHERE trs.id = v_source_id
    FOR UPDATE OF trs;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    IF v_source.transfer_request_item_id
       IS DISTINCT FROM NEW.transfer_request_item_id THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_ITEM_MISMATCH';
    END IF;

    IF v_source.transfer_request_id
       IS DISTINCT FROM v_request.id THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_MISMATCH';
    END IF;

    SELECT
        si.id,
        si.product_id,
        si.shipment_id,
        si.transfer_request_source_id,
        s.status AS shipment_status,
        s.trip_id
    INTO v_shipment_item
    FROM shipment_items si
    JOIN shipments s
        ON s.id = si.shipment_id
    WHERE si.id = NEW.shipment_item_id
      AND si.transfer_request_source_id = v_source.id
    FOR UPDATE OF si, s;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    IF v_shipment_item.product_id
       IS DISTINCT FROM v_request_item.product_id THEN
        RAISE EXCEPTION 'SHIPMENT_PRODUCT_MISMATCH';
    END IF;

    IF v_shipment_item.shipment_status <> 'in_transit' THEN
        RAISE EXCEPTION 'SHIPMENT_NOT_IN_TRANSIT';
    END IF;

    IF v_shipment_item.trip_id IS NOT NULL THEN
        SELECT *
        INTO v_trip
        FROM trips
        WHERE id = v_shipment_item.trip_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRIP_NOT_FOUND';
        END IF;
    END IF;

    IF NEW.disposition_type = 'return' THEN
        PERFORM 1
        FROM storage_points sp
        WHERE sp.id = NEW.destination_storage_point_id
          AND sp.status <> 'closed'
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'RETURN_STORAGE_POINT_NOT_AVAILABLE';
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS
    trg_validate_closure_salvage_disposition
ON closure_salvage_cargo_dispositions;

CREATE TRIGGER trg_validate_closure_salvage_disposition
BEFORE INSERT
ON closure_salvage_cargo_dispositions
FOR EACH ROW
EXECUTE FUNCTION validate_closure_salvage_disposition();


-- =========================================================
-- 5. VERIFY REQUIRED FUNCTIONS AND TRIGGERS
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.consume_inventory_reservation(uuid,integer,uuid,uuid,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION 'CONSUME_INVENTORY_RESERVATION_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.receive_shipment_item(uuid,integer,uuid,uuid,text)'
    ) IS NULL THEN
        RAISE EXCEPTION 'RECEIVE_SHIPMENT_ITEM_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.resolve_shipment_cargo(uuid,text,integer,uuid,uuid,text,uuid,text,text,text)'
    ) IS NULL THEN
        RAISE EXCEPTION 'RESOLVE_SHIPMENT_CARGO_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.validate_closure_salvage_disposition()'
    ) IS NULL THEN
        RAISE EXCEPTION 'CLOSURE_SALVAGE_DISPOSITION_VALIDATOR_NOT_FOUND';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_trigger t
        JOIN pg_class c
            ON c.oid = t.tgrelid
        JOIN pg_namespace n
            ON n.oid = c.relnamespace
        WHERE t.tgname = 'trg_validate_closure_salvage_disposition'
          AND c.relname = 'closure_salvage_cargo_dispositions'
          AND n.nspname = 'public'
          AND NOT t.tgisinternal
    ) THEN
        RAISE EXCEPTION 'CLOSURE_SALVAGE_DISPOSITION_TRIGGER_NOT_FOUND';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_trigger t
        JOIN pg_class c
            ON c.oid = t.tgrelid
        JOIN pg_namespace n
            ON n.oid = c.relnamespace
        WHERE t.tgname = 'trg_validate_closure_salvage_responsible_user'
          AND c.relname = 'closure_salvage_cargo_dispositions'
          AND n.nspname = 'public'
          AND NOT t.tgisinternal
    ) THEN
        RAISE EXCEPTION 'CLOSURE_SALVAGE_RESPONSIBLE_USER_TRIGGER_NOT_FOUND';
    END IF;
END;
$$;