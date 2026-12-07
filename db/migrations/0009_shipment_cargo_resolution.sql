-- =========================================================
-- 1. WRITEOFF ACCOUNTING INFORMATION
-- =========================================================

ALTER TABLE shipment_cargo_operations
    ADD COLUMN accounting_act_number TEXT;

ALTER TABLE shipment_cargo_operations
    ADD CONSTRAINT chk_shipment_cargo_writeoff_act
    CHECK (
        operation_type <> 'writeoff'
        OR (
            accounting_act_number IS NOT NULL
            AND BTRIM(accounting_act_number) <> ''
        )
    );


-- =========================================================
-- 2. CARGO RESOLUTION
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
    v_shipment_ref RECORD;
    v_request RECORD;
    v_request_item RECORD;
    v_source RECORD;
    v_trip RECORD;
    v_item RECORD;
    v_return_point RECORD;
    v_inventory RECORD;
    v_existing RECORD;

    v_loaded_quantity BIGINT;
    v_unloaded_quantity BIGINT;
    v_resolved_quantity BIGINT;
    v_remaining_quantity BIGINT;

    v_quantity_before INTEGER;
    v_block_id UUID;
BEGIN
    -- -----------------------------------------------------
    -- 1. Basic validation
    -- -----------------------------------------------------

    IF p_shipment_item_id IS NULL
       OR p_quantity IS NULL
       OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;

    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'ACTOR_REQUIRED';
    END IF;

    IF p_operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    IF p_reason_code IS NULL
       OR BTRIM(p_reason_code) = '' THEN
        RAISE EXCEPTION 'CARGO_RESOLUTION_REASON_REQUIRED';
    END IF;

    IF LENGTH(p_reason_code) > 100 THEN
        RAISE EXCEPTION 'REASON_CODE_TOO_LONG';
    END IF;

    IF p_comment IS NOT NULL
       AND LENGTH(p_comment) > 2000 THEN
        RAISE EXCEPTION 'COMMENT_TOO_LONG';
    END IF;

    IF p_operation_type NOT IN (
        'return',
        'loss',
        'writeoff'
    ) THEN
        RAISE EXCEPTION 'INVALID_CARGO_RESOLUTION_TYPE';
    END IF;

    IF p_operation_type = 'return' THEN
        IF p_return_storage_point_id IS NULL THEN
            RAISE EXCEPTION 'RETURN_STORAGE_POINT_REQUIRED';
        END IF;

        IF p_return_disposition NOT IN (
            'available',
            'blocked'
        ) THEN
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

        IF LENGTH(p_accounting_act_number) > 100 THEN
            RAISE EXCEPTION 'ACCOUNTING_ACT_NUMBER_TOO_LONG';
        END IF;
    ELSE
        IF p_accounting_act_number IS NOT NULL THEN
            RAISE EXCEPTION 'ACCOUNTING_ACT_NOT_ALLOWED';
        END IF;
    END IF;


    -- -----------------------------------------------------
    -- 2. Idempotency
    -- -----------------------------------------------------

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


    -- -----------------------------------------------------
    -- 3. Validate actor
    -- -----------------------------------------------------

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


    -- -----------------------------------------------------
    -- 4. Discover request, source and trip identifiers
    --    without acquiring row locks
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
        s.source_storage_point_id,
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
    -- 5. Lock transfer request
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
    -- 6. Lock request item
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
    -- 7. Lock source allocation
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

    IF v_source.source_storage_point_id
       IS DISTINCT FROM v_shipment_ref.source_storage_point_id THEN
        RAISE EXCEPTION 'SHIPMENT_SOURCE_MISMATCH';
    END IF;

    IF v_request_item.product_id
       IS DISTINCT FROM v_shipment_ref.product_id THEN
        RAISE EXCEPTION 'SHIPMENT_PRODUCT_MISMATCH';
    END IF;


    -- -----------------------------------------------------
    -- 8. Lock trip before shipment
    -- -----------------------------------------------------

    IF v_shipment_ref.trip_id IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_TRIP_REQUIRED';
    END IF;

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


    -- -----------------------------------------------------
    -- 9. Lock shipment and shipment item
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

    IF v_item.source_storage_point_id
       IS DISTINCT FROM v_source.source_storage_point_id THEN
        RAISE EXCEPTION 'SHIPMENT_SOURCE_MISMATCH';
    END IF;

    IF v_item.destination_storage_point_id
       IS DISTINCT FROM v_request.destination_storage_point_id THEN
        RAISE EXCEPTION 'SHIPMENT_DESTINATION_MISMATCH';
    END IF;


    -- -----------------------------------------------------
    -- 10. Calculate unresolved cargo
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
        RAISE EXCEPTION 'RESOLUTION_EXCEEDS_UNRESOLVED_CARGO';
    END IF;


    -- -----------------------------------------------------
    -- 11. Validate return storage point
    -- -----------------------------------------------------

    IF p_operation_type = 'return' THEN
        SELECT
            sp.id,
            sp.status
        INTO v_return_point
        FROM storage_points sp
        WHERE sp.id = p_return_storage_point_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'RETURN_STORAGE_POINT_NOT_FOUND';
        END IF;

        IF v_return_point.status = 'closed' THEN
            RAISE EXCEPTION 'RETURN_STORAGE_POINT_CLOSED';
        END IF;
    END IF;


    -- -----------------------------------------------------
    -- 12. Process physical return
    -- -----------------------------------------------------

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
        FROM inventory i
        WHERE i.storage_point_id = p_return_storage_point_id
          AND i.product_id = v_item.product_id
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


        -- Record inventory movement.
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


        -- Returned blocked cargo must have its own
        -- independently traceable inventory block.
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
                'inventory_block',
                v_block_id,
                p_reason_code,
                p_comment,
                p_user_id
            );

        END IF;

    END IF;


    -- -----------------------------------------------------
    -- 13. Record cargo resolution
    -- -----------------------------------------------------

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
                p_operation_key,
            'performed_by',
                p_user_id
        ),
        p_user_id
    );

    RETURN v_existing.id;
END;
$$;