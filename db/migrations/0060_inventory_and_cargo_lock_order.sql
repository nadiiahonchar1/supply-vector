
BEGIN;

-- =========================================================
-- 1. CONSUME INVENTORY RESERVATION
--
-- Canonical order:
-- request -> request item -> source
-- -> trip -> shipment -> shipment item
-- -> storage point -> inventory
-- -> reservation -> journals.
-- =========================================================

CREATE OR REPLACE FUNCTION public.consume_inventory_reservation(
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
    v_reservation_ref RECORD;
    v_reservation RECORD;
    v_inventory RECORD;
    v_request RECORD;
    v_source RECORD;
    v_shipment RECORD;
    v_context RECORD;
    v_balance RECORD;
    v_existing RECORD;

    v_storage_point_status TEXT;
    v_quantity_before INTEGER;
BEGIN
    IF p_reservation_id IS NULL
       OR p_shipment_item_id IS NULL
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'REQUIRED_ARGUMENT_MISSING';
    END IF;

    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    -- Idempotency.
    SELECT *
    INTO v_existing
    FROM public.inventory_reservation_movements
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.movement_type
                IS DISTINCT FROM 'consume'
           OR v_existing.quantity
                IS DISTINCT FROM p_quantity
           OR v_existing.reference_type
                IS DISTINCT FROM 'shipment_item'
           OR v_existing.reference_id
                IS DISTINCT FROM p_shipment_item_id
           OR v_existing.reservation_id
                IS DISTINCT FROM p_reservation_id
           OR v_existing.created_by
                IS DISTINCT FROM p_user_id THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.reservation_id;
    END IF;

    -- Discover reservation relationships without locking it.
    SELECT
        ir.id,
        ir.inventory_id,
        ir.transfer_request_source_id
    INTO v_reservation_ref
    FROM public.inventory_reservations ir
    WHERE ir.id = p_reservation_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RESERVATION_NOT_FOUND';
    END IF;

    -- Acquire request/source/trip/shipment/item locks.
    SELECT *
    INTO v_context
    FROM public.lock_shipment_cargo_operation_context(
        p_shipment_item_id
    );

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_CARGO_CONTEXT_NOT_FOUND';
    END IF;

    IF v_context.source_id
       IS DISTINCT FROM v_reservation_ref.transfer_request_source_id THEN
        RAISE EXCEPTION 'SHIPMENT_RESERVATION_SOURCE_MISMATCH';
    END IF;

    IF v_context.shipment_status <> 'pending' THEN
        RAISE EXCEPTION 'SHIPMENT_NOT_READY_FOR_LOADING';
    END IF;

    IF v_context.trip_status <> 'ready' THEN
        RAISE EXCEPTION 'TRIP_NOT_READY_FOR_LOADING';
    END IF;

    SELECT *
    INTO v_request
    FROM public.transfer_requests
    WHERE id = v_context.request_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    IF v_request.status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_EXECUTABLE';
    END IF;

    SELECT *
    INTO v_source
    FROM public.transfer_request_sources
    WHERE id = v_context.source_id;

    IF NOT FOUND OR NOT v_source.is_active THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_INACTIVE';
    END IF;

    SELECT
        si.id,
        si.shipment_id,
        si.product_id,
        si.planned_quantity,
        si.transfer_request_source_id,
        s.source_storage_point_id,
        s.destination_storage_point_id,
        s.status,
        s.trip_id
    INTO v_shipment
    FROM public.shipment_items si
    JOIN public.shipments s
        ON s.id = si.shipment_id
    WHERE si.id = p_shipment_item_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    IF v_shipment.transfer_request_source_id
       IS DISTINCT FROM v_source.id THEN
        RAISE EXCEPTION 'SHIPMENT_RESERVATION_SOURCE_MISMATCH';
    END IF;

    -- Lock source point before inventory.
    SELECT sp.status
    INTO v_storage_point_status
    FROM public.storage_points sp
    WHERE sp.id = v_source.source_storage_point_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SOURCE_STORAGE_POINT_NOT_FOUND';
    END IF;

    -- Lock inventory after storage point.
    SELECT *
    INTO v_inventory
    FROM public.inventory i
    WHERE i.id = v_reservation_ref.inventory_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
    END IF;

    IF v_inventory.storage_point_id
       IS DISTINCT FROM v_source.source_storage_point_id
       OR v_inventory.storage_point_id
       IS DISTINCT FROM v_shipment.source_storage_point_id THEN
        RAISE EXCEPTION 'SHIPMENT_SOURCE_MISMATCH';
    END IF;

    IF v_inventory.product_id
       IS DISTINCT FROM v_shipment.product_id THEN
        RAISE EXCEPTION 'SHIPMENT_PRODUCT_MISMATCH';
    END IF;

    -- Lock reservation only after inventory.
    SELECT *
    INTO v_reservation
    FROM public.inventory_reservations
    WHERE id = p_reservation_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RESERVATION_NOT_FOUND';
    END IF;

    IF v_reservation.inventory_id
            IS DISTINCT FROM v_inventory.id
       OR v_reservation.transfer_request_source_id
            IS DISTINCT FROM v_source.id THEN
        RAISE EXCEPTION 'RESERVATION_SOURCE_MISMATCH';
    END IF;

    -- Closed points are permitted only for inspected
    -- closure salvage sources.
    IF v_storage_point_status = 'closed' THEN

        IF v_request.request_type <> 'closure_salvage'
           OR v_request.storage_point_closure_id IS NULL
           OR v_source.closure_block_id IS NULL
           OR v_source.closure_inspection_id IS NULL THEN
            RAISE EXCEPTION 'STORAGE_POINT_CLOSED';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM public.storage_point_closure_blocks cb
            JOIN public.storage_point_closure_cycles cc
                ON cc.id = cb.closure_cycle_id
            WHERE cb.id = v_source.closure_block_id
              AND cb.closure_id =
                  v_request.storage_point_closure_id
              AND cb.storage_point_id =
                  v_inventory.storage_point_id
              AND cb.product_id =
                  v_inventory.product_id
              AND cc.reopened_at IS NULL
        ) THEN
            RAISE EXCEPTION 'INVALID_CLOSURE_BLOCK_SOURCE';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM public.storage_point_closure_inspections ci
            JOIN public.storage_point_closure_blocks cb
                ON cb.id = ci.closure_block_id
            JOIN public.storage_point_closure_cycles cc
                ON cc.id = cb.closure_cycle_id
            WHERE ci.id = v_source.closure_inspection_id
              AND ci.closure_block_id =
                  v_source.closure_block_id
              AND ci.closure_cycle_id =
                  cb.closure_cycle_id
              AND ci.suitable_quantity > 0
              AND cc.reopened_at IS NULL
        ) THEN
            RAISE EXCEPTION 'INVALID_CLOSURE_INSPECTION_SOURCE';
        END IF;

    ELSIF v_request.request_type = 'closure_salvage' THEN
        RAISE EXCEPTION 'CLOSURE_SOURCE_NOT_CLOSED';
    END IF;

    -- Use the canonical cargo balance. This accounts for
    -- cargo unloaded before departure and available for
    -- reloading into the same shipment.
    SELECT *
    INTO v_balance
    FROM public.get_shipment_item_physical_cargo_balance(
        p_shipment_item_id
    );

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    IF v_balance.remaining_to_load < p_quantity THEN
        RAISE EXCEPTION 'LOADING_EXCEEDS_REMAINING_PLAN';
    END IF;

    IF (
        v_reservation.reserved_quantity::BIGINT
        - v_reservation.consumed_quantity::BIGINT
        - v_reservation.released_quantity::BIGINT
    ) < p_quantity THEN
        RAISE EXCEPTION 'INSUFFICIENT_REMAINING_RESERVATION';
    END IF;

    IF v_inventory.quantity < p_quantity
       OR v_inventory.reserved_quantity < p_quantity THEN
        RAISE EXCEPTION 'INVENTORY_RESERVATION_BALANCE_MISMATCH';
    END IF;

    v_quantity_before := v_inventory.quantity;

    UPDATE public.inventory
    SET
        quantity = quantity - p_quantity,
        reserved_quantity = reserved_quantity - p_quantity,
        updated_at = NOW()
    WHERE id = v_inventory.id;

    UPDATE public.inventory_reservations
    SET
        consumed_quantity = consumed_quantity + p_quantity,
        updated_at = NOW()
    WHERE id = p_reservation_id;

    INSERT INTO public.inventory_movements (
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
        created_by,
        operation_key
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
        p_user_id,
        p_operation_key
    );

    INSERT INTO public.inventory_reservation_movements (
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

    INSERT INTO public.shipment_cargo_operations (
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
--
-- Lock request context before destination point and inventory.
-- =========================================================

CREATE OR REPLACE FUNCTION public.receive_shipment_item(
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
    v_context RECORD;
    v_request RECORD;
    v_item RECORD;
    v_point RECORD;
    v_inventory RECORD;
    v_balance RECORD;
    v_existing RECORD;

    v_quantity_before INTEGER;
    v_operation_id UUID;
BEGIN
    IF p_shipment_item_id IS NULL
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'REQUIRED_ARGUMENT_MISSING';
    END IF;

    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;

    IF p_comment IS NOT NULL
       AND LENGTH(p_comment) > 2000 THEN
        RAISE EXCEPTION 'COMMENT_TOO_LONG';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    SELECT *
    INTO v_existing
    FROM public.shipment_cargo_operations
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.operation_type
                IS DISTINCT FROM 'receive'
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

    SELECT *
    INTO v_context
    FROM public.lock_shipment_cargo_operation_context(
        p_shipment_item_id
    );

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_CARGO_CONTEXT_NOT_FOUND';
    END IF;

    IF v_context.shipment_status <> 'in_transit'
       OR v_context.trip_status <> 'in_transit' THEN
        RAISE EXCEPTION 'SHIPMENT_OR_TRIP_NOT_IN_TRANSIT';
    END IF;

    SELECT *
    INTO v_request
    FROM public.transfer_requests
    WHERE id = v_context.request_id;

    IF NOT FOUND
       OR v_request.status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_EXECUTABLE';
    END IF;

    SELECT
        si.id,
        si.shipment_id,
        si.product_id,
        s.destination_storage_point_id
    INTO v_item
    FROM public.shipment_items si
    JOIN public.shipments s
        ON s.id = si.shipment_id
    WHERE si.id = p_shipment_item_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    -- The receiving user must be an active responsible
    -- employee assigned to this destination.
    IF NOT EXISTS (
        SELECT 1
        FROM public.users u
        JOIN public.employees e
            ON e.user_id = u.id
        JOIN public.storage_point_responsibles spr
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

    -- Destination point before inventory.
    SELECT
        sp.id,
        sp.status
    INTO v_point
    FROM public.storage_points sp
    WHERE sp.id = v_item.destination_storage_point_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'DESTINATION_STORAGE_POINT_NOT_FOUND';
    END IF;

    IF v_point.status = 'closed' THEN
        RAISE EXCEPTION 'DESTINATION_STORAGE_POINT_CLOSED';
    END IF;

    SELECT *
    INTO v_balance
    FROM public.get_shipment_item_physical_cargo_balance(
        p_shipment_item_id
    );

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    IF v_balance.unresolved_quantity < p_quantity THEN
        RAISE EXCEPTION 'RECEIPT_EXCEEDS_UNRESOLVED_CARGO';
    END IF;

    INSERT INTO public.inventory (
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
    FROM public.inventory
    WHERE storage_point_id = v_item.destination_storage_point_id
      AND product_id = v_item.product_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'DESTINATION_INVENTORY_NOT_FOUND';
    END IF;

    v_quantity_before := v_inventory.quantity;

    UPDATE public.inventory
    SET
        quantity = quantity + p_quantity,
        updated_at = NOW()
    WHERE id = v_inventory.id;

    INSERT INTO public.inventory_movements (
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
        created_by,
        operation_key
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
        p_user_id,
        p_operation_key
    );

    INSERT INTO public.shipment_cargo_operations (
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
    INTO v_operation_id;

    INSERT INTO public.shipment_events (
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

    RETURN v_operation_id;
END;
$$;


-- =========================================================
-- 3. RESOLVE SHIPMENT CARGO
--
-- Return, loss and write-off all consume unresolved cargo.
-- Blocked returns create a complete independent block journal.
-- =========================================================

CREATE OR REPLACE FUNCTION public.resolve_shipment_cargo(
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
    v_context RECORD;
    v_request RECORD;
    v_item RECORD;
    v_point RECORD;
    v_inventory RECORD;
    v_balance RECORD;
    v_existing RECORD;

    v_quantity_before INTEGER;
    v_block_id UUID;
    v_operation_id UUID;
    v_block_comment TEXT;
BEGIN
    IF p_shipment_item_id IS NULL
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'REQUIRED_ARGUMENT_MISSING';
    END IF;

    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;

    IF NULLIF(BTRIM(p_reason_code), '') IS NULL
       OR LENGTH(p_reason_code) > 100 THEN
        RAISE EXCEPTION 'CARGO_RESOLUTION_REASON_REQUIRED';
    END IF;

    IF p_comment IS NOT NULL
       AND LENGTH(p_comment) > 2000 THEN
        RAISE EXCEPTION 'COMMENT_TOO_LONG';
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

        IF p_accounting_act_number IS NOT NULL THEN
            RAISE EXCEPTION 'ACCOUNTING_ACT_NOT_ALLOWED';
        END IF;
    ELSE
        IF p_return_storage_point_id IS NOT NULL
           OR p_return_disposition IS NOT NULL THEN
            RAISE EXCEPTION 'RETURN_ARGUMENTS_NOT_ALLOWED';
        END IF;
    END IF;

    IF p_operation_type = 'writeoff' THEN
        IF NULLIF(BTRIM(p_accounting_act_number), '') IS NULL
           OR LENGTH(p_accounting_act_number) > 100 THEN
            RAISE EXCEPTION 'WRITEOFF_ACCOUNTING_ACT_REQUIRED';
        END IF;
    ELSIF p_accounting_act_number IS NOT NULL THEN
        RAISE EXCEPTION 'ACCOUNTING_ACT_NOT_ALLOWED';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    SELECT *
    INTO v_existing
    FROM public.shipment_cargo_operations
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
        FROM public.users u
        JOIN public.employees e
            ON e.user_id = u.id
        WHERE u.id = p_user_id
          AND u.is_active = TRUE
          AND u.deleted_at IS NULL
          AND e.is_active = TRUE
    ) THEN
        RAISE EXCEPTION 'ACTIVE_EMPLOYEE_REQUIRED';
    END IF;

    SELECT *
    INTO v_context
    FROM public.lock_shipment_cargo_operation_context(
        p_shipment_item_id
    );

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_CARGO_CONTEXT_NOT_FOUND';
    END IF;

    IF v_context.shipment_status <> 'in_transit'
       OR v_context.trip_status <> 'in_transit' THEN
        RAISE EXCEPTION 'SHIPMENT_OR_TRIP_NOT_IN_TRANSIT';
    END IF;

    SELECT *
    INTO v_request
    FROM public.transfer_requests
    WHERE id = v_context.request_id;

    IF NOT FOUND
       OR v_request.status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_EXECUTABLE';
    END IF;

    SELECT
        si.id,
        si.shipment_id,
        si.product_id
    INTO v_item
    FROM public.shipment_items si
    WHERE si.id = p_shipment_item_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    SELECT *
    INTO v_balance
    FROM public.get_shipment_item_physical_cargo_balance(
        p_shipment_item_id
    );

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    IF v_balance.unresolved_quantity < p_quantity THEN
        RAISE EXCEPTION 'RESOLUTION_EXCEEDS_UNRESOLVED_CARGO';
    END IF;

    IF p_operation_type = 'return' THEN

        -- Return point must be locked before its inventory row.
        SELECT
            sp.id,
            sp.status
        INTO v_point
        FROM public.storage_points sp
        WHERE sp.id = p_return_storage_point_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'RETURN_STORAGE_POINT_NOT_FOUND';
        END IF;

        IF v_point.status = 'closed' THEN
            RAISE EXCEPTION 'RETURN_STORAGE_POINT_CLOSED';
        END IF;

        INSERT INTO public.inventory (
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
        FROM public.inventory
        WHERE storage_point_id = p_return_storage_point_id
          AND product_id = v_item.product_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'RETURN_INVENTORY_NOT_FOUND';
        END IF;

        v_quantity_before := v_inventory.quantity;

        UPDATE public.inventory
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

        INSERT INTO public.inventory_movements (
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
            created_by,
            operation_key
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
            p_user_id,
            p_operation_key
        );

        IF p_return_disposition = 'blocked' THEN

            v_block_comment := BTRIM(p_reason_code)
                || CASE
                    WHEN NULLIF(BTRIM(p_comment), '') IS NULL
                    THEN ''
                    ELSE ': ' || BTRIM(p_comment)
                   END;

            IF LENGTH(v_block_comment) > 2000 THEN
                RAISE EXCEPTION 'INVENTORY_BLOCK_COMMENT_TOO_LONG';
            END IF;

            INSERT INTO public.inventory_blocks (
                inventory_id,
                reason,
                initial_quantity,
                unblocked_quantity,
                created_by,
                comment,
                operation_key
            )
            VALUES (
                v_inventory.id,
                'damage',
                p_quantity,
                0,
                p_user_id,
                v_block_comment,
                p_operation_key
            )
            RETURNING id
            INTO v_block_id;

            INSERT INTO public.inventory_block_movements (
                block_id,
                movement_type,
                quantity,
                reference_type,
                reference_id,
                reason,
                comment,
                created_by,
                operation_key
            )
            VALUES (
                v_block_id,
                'block',
                p_quantity,
                'inventory_block',
                v_block_id,
                'damage',
                v_block_comment,
                p_user_id,
                p_operation_key
            );
        END IF;
    END IF;

    INSERT INTO public.shipment_cargo_operations (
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
        BTRIM(p_reason_code),
        p_comment,
        p_user_id,
        p_accounting_act_number
    )
    RETURNING id
    INTO v_operation_id;

    INSERT INTO public.shipment_events (
        shipment_id,
        event_type,
        description,
        metadata,
        created_by
    )
    VALUES (
        v_item.shipment_id,
        'cargo_' || p_operation_type,
        BTRIM(p_reason_code),
        jsonb_build_object(
            'shipment_item_id', p_shipment_item_id,
            'quantity', p_quantity,
            'operation_type', p_operation_type,
            'return_storage_point_id', p_return_storage_point_id,
            'return_disposition', p_return_disposition,
            'accounting_act_number', p_accounting_act_number,
            'operation_key', p_operation_key
        ),
        p_user_id
    );

    RETURN v_operation_id;
END;
$$;


-- =========================================================
-- 4. VALIDATE CLOSURE SALVAGE DISPOSITION
--
-- Reuse the canonical cargo context lock helper.
-- This prevents shipment/item locks from preceding trip locks.
-- =========================================================

CREATE OR REPLACE FUNCTION public.validate_closure_salvage_disposition()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_context RECORD;
    v_request RECORD;
    v_item RECORD;
    v_source RECORD;
    v_point RECORD;
BEGIN
    SELECT *
    INTO v_context
    FROM public.lock_shipment_cargo_operation_context(
        NEW.shipment_item_id
    );

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_CARGO_CONTEXT_NOT_FOUND';
    END IF;

    SELECT *
    INTO v_request
    FROM public.transfer_requests
    WHERE id = v_context.request_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    IF v_request.request_type <> 'closure_salvage' THEN
        RAISE EXCEPTION 'NOT_A_CLOSURE_SALVAGE_REQUEST';
    END IF;

    IF v_request.status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_EXECUTABLE';
    END IF;

    IF v_context.shipment_status <> 'in_transit'
       OR v_context.trip_status <> 'in_transit' THEN
        RAISE EXCEPTION 'SHIPMENT_OR_TRIP_NOT_IN_TRANSIT';
    END IF;

    SELECT
        tri.id,
        tri.product_id,
        tri.transfer_request_id
    INTO v_item
    FROM public.transfer_request_items tri
    WHERE tri.id = NEW.transfer_request_item_id;

    IF NOT FOUND
       OR v_item.id IS DISTINCT FROM v_context.request_item_id
       OR v_item.transfer_request_id IS DISTINCT FROM v_request.id THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_MISMATCH';
    END IF;

    SELECT *
    INTO v_source
    FROM public.transfer_request_sources
    WHERE id = v_context.source_id;

    IF NOT FOUND
       OR v_source.transfer_request_item_id
            IS DISTINCT FROM NEW.transfer_request_item_id THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_SOURCE_MISMATCH';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.shipment_items si
        WHERE si.id = NEW.shipment_item_id
          AND si.transfer_request_source_id = v_source.id
          AND si.product_id = v_item.product_id
    ) THEN
        RAISE EXCEPTION 'SHIPMENT_PRODUCT_OR_SOURCE_MISMATCH';
    END IF;

    IF NEW.disposition_type = 'return' THEN
        SELECT
            sp.id,
            sp.status
        INTO v_point
        FROM public.storage_points sp
        WHERE sp.id = NEW.destination_storage_point_id
        FOR UPDATE;

        IF NOT FOUND OR v_point.status = 'closed' THEN
            RAISE EXCEPTION 'RETURN_STORAGE_POINT_NOT_AVAILABLE';
        END IF;
    END IF;

    RETURN NEW;
END;
$$;


-- =========================================================
-- 5. VALIDATE RESPONSIBLE EMPLOYEE ASSIGNMENT
--
-- For a return, the responsible employee must be assigned
-- to the return point. For loss/write-off, the employee
-- must be assigned to the shipment destination.
-- =========================================================

CREATE OR REPLACE FUNCTION
public.validate_closure_salvage_disposition_responsible_user()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_required_storage_point_id UUID;
BEGIN
    SELECT
        CASE
            WHEN NEW.disposition_type = 'return'
                THEN NEW.destination_storage_point_id
            ELSE s.destination_storage_point_id
        END
    INTO v_required_storage_point_id
    FROM public.shipment_items si
    JOIN public.shipments s
        ON s.id = si.shipment_id
    WHERE si.id = NEW.shipment_item_id;

    IF NOT FOUND OR v_required_storage_point_id IS NULL THEN
        RAISE EXCEPTION 'DISPOSITION_STORAGE_POINT_NOT_FOUND';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.users u
        JOIN public.employees e
            ON e.user_id = u.id
        JOIN public.storage_point_responsibles spr
            ON spr.employee_id = e.id
        WHERE u.id = NEW.responsible_user_id
          AND u.is_active = TRUE
          AND u.deleted_at IS NULL
          AND e.is_active = TRUE
          AND spr.storage_point_id =
              v_required_storage_point_id
          AND spr.valid_from <= CURRENT_DATE
          AND (
              spr.valid_until IS NULL
              OR spr.valid_until >= CURRENT_DATE
          )
    ) THEN
        RAISE EXCEPTION
            'ACTIVE_ASSIGNED_STORAGE_POINT_RESPONSIBLE_REQUIRED';
    END IF;

    RETURN NEW;
END;
$$;


-- =========================================================
-- 6. VERIFY REQUIRED FUNCTIONS, COLUMNS AND TRIGGERS
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.lock_shipment_cargo_operation_context(uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'SHIPMENT_CARGO_CONTEXT_LOCK_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.get_shipment_item_physical_cargo_balance(uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'SHIPMENT_CARGO_BALANCE_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.consume_inventory_reservation(uuid,integer,uuid,uuid,uuid)'
    ) IS NULL
       OR to_regprocedure(
        'public.receive_shipment_item(uuid,integer,uuid,uuid,text)'
    ) IS NULL
       OR to_regprocedure(
        'public.resolve_shipment_cargo(uuid,text,integer,uuid,uuid,text,uuid,text,text,text)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'SHIPMENT_PHYSICAL_OPERATION_FUNCTION_MISSING';
    END IF;

    IF to_regprocedure(
        'public.validate_closure_salvage_disposition()'
    ) IS NULL
       OR to_regprocedure(
        'public.validate_closure_salvage_disposition_responsible_user()'
    ) IS NULL THEN
        RAISE EXCEPTION
            'CLOSURE_SALVAGE_DISPOSITION_VALIDATOR_MISSING';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_attribute
        WHERE attrelid = 'public.inventory_movements'::REGCLASS
          AND attname = 'operation_key'
          AND NOT attisdropped
    ) THEN
        RAISE EXCEPTION
            'INVENTORY_MOVEMENT_OPERATION_KEY_COLUMN_MISSING';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_attribute
        WHERE attrelid = 'public.shipment_cargo_operations'::REGCLASS
          AND attname = 'accounting_act_number'
          AND NOT attisdropped
    ) THEN
        RAISE EXCEPTION
            'CARGO_ACCOUNTING_ACT_COLUMN_MISSING';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_trigger t
        JOIN pg_class c
            ON c.oid = t.tgrelid
        JOIN pg_namespace n
            ON n.oid = c.relnamespace
        WHERE t.tgname =
            'trg_validate_closure_salvage_disposition'
          AND c.relname =
            'closure_salvage_cargo_dispositions'
          AND n.nspname = 'public'
          AND NOT t.tgisinternal
    ) THEN
        RAISE EXCEPTION
            'CLOSURE_SALVAGE_DISPOSITION_TRIGGER_NOT_FOUND';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_trigger t
        JOIN pg_class c
            ON c.oid = t.tgrelid
        JOIN pg_namespace n
            ON n.oid = c.relnamespace
        WHERE t.tgname =
            'trg_validate_closure_salvage_responsible_user'
          AND c.relname =
            'closure_salvage_cargo_dispositions'
          AND n.nspname = 'public'
          AND NOT t.tgisinternal
    ) THEN
        RAISE EXCEPTION
            'CLOSURE_SALVAGE_RESPONSIBLE_USER_TRIGGER_NOT_FOUND';
    END IF;
END;
$$;

COMMIT;
