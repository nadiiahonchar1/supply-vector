-- =========================================================
-- 1. RECEIVE SHIPMENT CARGO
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
    v_shipment_ref RECORD;
    v_request RECORD;
    v_request_item RECORD;
    v_source RECORD;
    v_trip RECORD;
    v_item RECORD;
    v_point RECORD;
    v_inventory RECORD;
    v_existing RECORD;

    v_loaded_quantity BIGINT;
    v_unloaded_quantity BIGINT;
    v_resolved_quantity BIGINT;
    v_remaining_quantity BIGINT;

    v_quantity_before INTEGER;
BEGIN
    -- -----------------------------------------------------
    -- Basic validation
    -- -----------------------------------------------------

    IF p_shipment_item_id IS NULL
       OR p_quantity IS NULL
       OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;

    IF p_operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'ACTOR_REQUIRED';
    END IF;

    IF p_comment IS NOT NULL
       AND LENGTH(p_comment) > 2000 THEN
        RAISE EXCEPTION 'COMMENT_TOO_LONG';
    END IF;


    -- -----------------------------------------------------
    -- Idempotency
    -- -----------------------------------------------------

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    SELECT *
    INTO v_existing
    FROM shipment_cargo_operations
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.operation_type <> 'receive'
           OR v_existing.shipment_item_id
                IS DISTINCT FROM p_shipment_item_id
           OR v_existing.quantity
                IS DISTINCT FROM p_quantity
           OR v_existing.performed_by
                IS DISTINCT FROM p_user_id
           OR v_existing.comment
                IS DISTINCT FROM p_comment THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.id;
    END IF;


    -- -----------------------------------------------------
    -- Discover request, source, shipment and trip IDs.
    -- This read intentionally does not acquire row locks.
    -- -----------------------------------------------------

    SELECT
        si.id,
        si.shipment_id,
        si.transfer_request_source_id,
        si.product_id,
        si.planned_quantity,
        trs.transfer_request_id,
        trs.transfer_request_item_id,
        trs.source_storage_point_id,
        s.trip_id,
        s.destination_storage_point_id
    INTO v_shipment_ref
    FROM shipment_items si
    JOIN shipments s
        ON s.id = si.shipment_id
    JOIN transfer_request_sources trs
        ON trs.id = si.transfer_request_source_id
    WHERE si.id = p_shipment_item_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;


    -- -----------------------------------------------------
    -- 1. Lock transfer request
    -- -----------------------------------------------------

    SELECT
        tr.id,
        tr.status,
        tr.destination_storage_point_id
    INTO v_request
    FROM transfer_requests tr
    WHERE tr.id = v_shipment_ref.transfer_request_id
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


    -- -----------------------------------------------------
    -- 2. Lock request item
    -- -----------------------------------------------------

    SELECT
        tri.id,
        tri.transfer_request_id,
        tri.product_id
    INTO v_request_item
    FROM transfer_request_items tri
    WHERE tri.id = v_shipment_ref.transfer_request_item_id
      AND tri.transfer_request_id = v_request.id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;


    -- -----------------------------------------------------
    -- 3. Lock source allocation
    -- -----------------------------------------------------

    SELECT
        trs.id,
        trs.transfer_request_id,
        trs.transfer_request_item_id,
        trs.source_storage_point_id
    INTO v_source
    FROM transfer_request_sources trs
    WHERE trs.id = v_shipment_ref.transfer_request_source_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    IF v_source.transfer_request_id
       IS DISTINCT FROM v_request.id
       OR v_source.transfer_request_item_id
       IS DISTINCT FROM v_request_item.id THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_SOURCE_MISMATCH';
    END IF;

    IF v_shipment_ref.product_id
       IS DISTINCT FROM v_request_item.product_id THEN
        RAISE EXCEPTION 'SHIPMENT_PRODUCT_MISMATCH';
    END IF;


    -- -----------------------------------------------------
    -- 4. Lock trip before shipment
    -- -----------------------------------------------------

    IF v_shipment_ref.trip_id IS NOT NULL THEN
        SELECT *
        INTO v_trip
        FROM trips
        WHERE id = v_shipment_ref.trip_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRIP_NOT_FOUND';
        END IF;

        IF v_trip.status <> 'in_transit' THEN
            RAISE EXCEPTION 'TRIP_NOT_IN_TRANSIT';
        END IF;
    ELSE
        RAISE EXCEPTION 'SHIPMENT_TRIP_REQUIRED';
    END IF;


    -- -----------------------------------------------------
    -- 5. Lock shipment and shipment item
    -- -----------------------------------------------------

    SELECT
        si.id,
        si.shipment_id,
        si.product_id,
        si.planned_quantity,
        si.transfer_request_source_id,
        s.status AS shipment_status,
        s.source_storage_point_id,
        s.destination_storage_point_id,
        s.trip_id
    INTO v_item
    FROM shipment_items si
    JOIN shipments s
        ON s.id = si.shipment_id
    WHERE si.id = p_shipment_item_id
    FOR UPDATE OF s, si;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    IF v_item.trip_id IS DISTINCT FROM v_trip.id THEN
        RAISE EXCEPTION 'SHIPMENT_TRIP_CHANGED';
    END IF;

    IF v_item.shipment_status <> 'in_transit' THEN
        RAISE EXCEPTION 'SHIPMENT_NOT_IN_TRANSIT';
    END IF;

    IF v_item.destination_storage_point_id
       IS DISTINCT FROM v_request.destination_storage_point_id THEN
        RAISE EXCEPTION 'SHIPMENT_DESTINATION_MISMATCH';
    END IF;

    IF v_item.source_storage_point_id
       IS DISTINCT FROM v_source.source_storage_point_id THEN
        RAISE EXCEPTION 'SHIPMENT_SOURCE_MISMATCH';
    END IF;


    -- -----------------------------------------------------
    -- 6. Validate destination responsible person
    -- -----------------------------------------------------

    IF NOT EXISTS (
        SELECT 1
        FROM users u
        JOIN employees e
            ON e.user_id = u.id
        JOIN storage_point_responsibles spr
            ON spr.employee_id = e.id
        WHERE u.id = p_user_id
          AND u.is_active = TRUE
          AND u.deleted_at IS NULL
          AND e.is_active = TRUE
          AND spr.storage_point_id =
              v_item.destination_storage_point_id
          AND spr.valid_from <= CURRENT_DATE
          AND (
              spr.valid_until IS NULL
              OR spr.valid_until >= CURRENT_DATE
          )
    ) THEN
        RAISE EXCEPTION 'DESTINATION_RESPONSIBLE_REQUIRED';
    END IF;


    -- -----------------------------------------------------
    -- 7. Lock destination storage point
    -- -----------------------------------------------------

    SELECT
        sp.id,
        sp.status
    INTO v_point
    FROM storage_points sp
    WHERE sp.id = v_item.destination_storage_point_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'DESTINATION_STORAGE_POINT_NOT_FOUND';
    END IF;

    IF v_point.status = 'closed' THEN
        RAISE EXCEPTION 'DESTINATION_STORAGE_POINT_CLOSED';
    END IF;


    -- -----------------------------------------------------
    -- 8. Calculate unresolved cargo
    -- -----------------------------------------------------

    SELECT
        COALESCE(
            SUM(quantity) FILTER (
                WHERE operation_type = 'load'
            ),
            0
        )::BIGINT,
        COALESCE(
            SUM(quantity) FILTER (
                WHERE operation_type = 'unload_before_departure'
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
        v_unloaded_quantity,
        v_resolved_quantity
    FROM shipment_cargo_operations
    WHERE shipment_item_id = p_shipment_item_id;

    v_remaining_quantity :=
        v_loaded_quantity
        - v_unloaded_quantity
        - v_resolved_quantity;

    IF v_remaining_quantity < p_quantity THEN
        RAISE EXCEPTION 'RECEIPT_EXCEEDS_UNRESOLVED_CARGO';
    END IF;


    -- -----------------------------------------------------
    -- 9. Create destination inventory row if necessary
    -- -----------------------------------------------------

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


    -- -----------------------------------------------------
    -- 10. Lock destination inventory
    -- -----------------------------------------------------

    SELECT *
    INTO v_inventory
    FROM inventory i
    WHERE i.storage_point_id =
        v_item.destination_storage_point_id
      AND i.product_id = v_item.product_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'DESTINATION_INVENTORY_NOT_FOUND';
    END IF;


    -- -----------------------------------------------------
    -- 11. Update inventory balance
    -- -----------------------------------------------------

    v_quantity_before := v_inventory.quantity;

    UPDATE inventory
    SET
        quantity = quantity + p_quantity,
        updated_at = NOW()
    WHERE id = v_inventory.id;


    -- -----------------------------------------------------
    -- 12. Record inventory movement
    -- -----------------------------------------------------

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


    -- -----------------------------------------------------
    -- 13. Record physical cargo operation
    -- -----------------------------------------------------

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
    )
    RETURNING id
    INTO v_existing;


    -- -----------------------------------------------------
    -- 14. Record shipment event
    -- -----------------------------------------------------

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
            'operation_key', p_operation_key,
            'performed_by', p_user_id
        ),
        p_user_id
    );

    RETURN v_existing.id;
END;
$$;