
-- =========================================================
-- 0046_salvage_shipments.sql
--
-- Shipment creation and source validation.
--
-- Canonical lock order:
-- transfer request
-- -> transfer request item
-- -> transfer request source
-- -> trip
-- -> shipment
-- -> shipment item
--
-- Inventory reservation consumption is finalized in 0060.
-- =========================================================


-- =========================================================
-- 1. VALIDATE SHIPMENT ITEM SOURCE
-- =========================================================

CREATE OR REPLACE FUNCTION validate_shipment_transfer_source()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_shipment RECORD;
    v_request RECORD;
    v_request_item RECORD;
    v_source RECORD;
    v_inspection RECORD;
    v_reservation RECORD;

    v_assigned_quantity BIGINT;
    v_remaining_reserved BIGINT;
BEGIN
    IF NEW.shipment_id IS NULL
       OR NEW.transfer_request_source_id IS NULL
       OR NEW.product_id IS NULL
       OR NEW.planned_quantity IS NULL
       OR NEW.planned_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_SHIPMENT_ITEM';
    END IF;

    -- Read shipment identifiers without locking the shipment.
    SELECT
        s.id,
        s.transfer_request_id,
        s.source_storage_point_id,
        s.destination_storage_point_id,
        s.status
    INTO v_shipment
    FROM shipments s
    WHERE s.id = NEW.shipment_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_NOT_FOUND';
    END IF;

    -- 1. Lock request.
    SELECT
        tr.id,
        tr.status,
        tr.request_type,
        tr.storage_point_closure_id,
        tr.destination_storage_point_id
    INTO v_request
    FROM transfer_requests tr
    WHERE tr.id = v_shipment.transfer_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    -- 2. Discover the request item ID without locking it.
    SELECT trs.transfer_request_item_id
    INTO v_source
    FROM transfer_request_sources trs
    WHERE trs.id = NEW.transfer_request_source_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    -- 3. Lock request item.
    SELECT
        tri.id,
        tri.transfer_request_id,
        tri.product_id
    INTO v_request_item
    FROM transfer_request_items tri
    WHERE tri.id = v_source.transfer_request_item_id
      AND tri.transfer_request_id = v_request.id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;

    -- 4. Lock source allocation.
    SELECT
        trs.id,
        trs.transfer_request_id,
        trs.transfer_request_item_id,
        trs.source_storage_point_id,
        trs.allocated_quantity,
        trs.is_active,
        trs.closure_block_id,
        trs.closure_inspection_id
    INTO v_source
    FROM transfer_request_sources trs
    WHERE trs.id = NEW.transfer_request_source_id
      AND trs.transfer_request_item_id = v_request_item.id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    IF v_source.transfer_request_id
       IS DISTINCT FROM v_request.id THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_SOURCE_MISMATCH';
    END IF;

    IF NOT v_source.is_active THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_INACTIVE';
    END IF;

    IF v_request.status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_EXECUTABLE';
    END IF;

    IF v_shipment.status <> 'pending' THEN
        RAISE EXCEPTION 'SHIPMENT_ITEMS_IMMUTABLE_AFTER_DEPARTURE';
    END IF;

    IF v_shipment.destination_storage_point_id
       IS DISTINCT FROM v_request.destination_storage_point_id THEN
        RAISE EXCEPTION 'SHIPMENT_DESTINATION_MISMATCH';
    END IF;

    IF v_source.source_storage_point_id
       IS DISTINCT FROM v_shipment.source_storage_point_id THEN
        RAISE EXCEPTION 'SHIPMENT_SOURCE_MISMATCH';
    END IF;

    IF v_request_item.product_id
       IS DISTINCT FROM NEW.product_id THEN
        RAISE EXCEPTION 'SHIPMENT_PRODUCT_MISMATCH';
    END IF;

    IF NEW.planned_quantity > v_source.allocated_quantity THEN
        RAISE EXCEPTION 'SHIPMENT_QUANTITY_EXCEEDS_SOURCE_ALLOCATION';
    END IF;

    -- Standard shipment cannot use closure-specific sources.
    IF v_request.request_type = 'standard' THEN

        IF v_source.closure_block_id IS NOT NULL
           OR v_source.closure_inspection_id IS NOT NULL THEN
            RAISE EXCEPTION 'STANDARD_REQUEST_HAS_CLOSURE_SOURCE';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM storage_points sp
            WHERE sp.id = v_source.source_storage_point_id
              AND sp.status <> 'closed'
        ) THEN
            RAISE EXCEPTION 'STORAGE_POINT_CLOSED';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM storage_points sp
            WHERE sp.id = v_request.destination_storage_point_id
              AND sp.status <> 'closed'
        ) THEN
            RAISE EXCEPTION 'DESTINATION_NOT_AVAILABLE';
        END IF;

    -- Closure salvage shipment must reference the exact
    -- active closure cycle and a suitable inspection.
    ELSIF v_request.request_type = 'closure_salvage' THEN

        IF v_request.storage_point_closure_id IS NULL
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
            WHERE sp.id = v_request.destination_storage_point_id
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
              AND cb.closure_cycle_id =
                  v_request.storage_point_closure_id
              AND cb.storage_point_id =
                  v_source.source_storage_point_id
              AND cb.product_id = v_request_item.product_id
              AND cc.reopened_at IS NULL
        ) THEN
            RAISE EXCEPTION 'INVALID_CLOSURE_BLOCK_SOURCE';
        END IF;

        SELECT
            ci.id,
            ci.closure_block_id,
            ci.closure_cycle_id,
            ci.suitable_quantity
        INTO v_inspection
        FROM storage_point_closure_inspections ci
        JOIN storage_point_closure_blocks cb
            ON cb.id = ci.closure_block_id
        JOIN storage_point_closure_cycles cc
            ON cc.id = cb.closure_cycle_id
        WHERE ci.id = v_source.closure_inspection_id
          AND ci.closure_block_id = v_source.closure_block_id
          AND ci.closure_cycle_id =
              v_request.storage_point_closure_id
          AND ci.suitable_quantity > 0
          AND cc.reopened_at IS NULL;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'INVALID_CLOSURE_INSPECTION_SOURCE';
        END IF;

        IF v_inspection.suitable_quantity
           < v_source.allocated_quantity THEN
            RAISE EXCEPTION 'SOURCE_ALLOCATION_EXCEEDS_INSPECTED_QUANTITY';
        END IF;

    ELSE
        RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_TYPE';
    END IF;

    -- Read the reservation balance. The request lock serializes
    -- shipment creation and request-level reservation changes.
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
    WHERE ir.transfer_request_source_id = v_source.id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RESERVATION_NOT_FOUND';
    END IF;

    IF v_reservation.storage_point_id
       IS DISTINCT FROM v_source.source_storage_point_id
       OR v_reservation.product_id
       IS DISTINCT FROM v_request_item.product_id THEN
        RAISE EXCEPTION 'RESERVATION_SOURCE_MISMATCH';
    END IF;

    v_remaining_reserved :=
        v_reservation.reserved_quantity::BIGINT
        - v_reservation.consumed_quantity::BIGINT
        - v_reservation.released_quantity::BIGINT;

    IF v_remaining_reserved < 0 THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_BALANCE';
    END IF;

    -- Existing shipments reserve the part of their plan
    -- that has not yet been physically loaded.
    --
    -- Cargo unloaded before departure becomes available
    -- for reloading in the same shipment.
    SELECT COALESCE(
        SUM(
            GREATEST(
                si.planned_quantity::BIGINT
                - COALESCE(cargo.loaded_quantity, 0)
                + COALESCE(cargo.unloaded_quantity, 0),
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
        SELECT
            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'load'
                ),
                0
            )::BIGINT AS loaded_quantity,

            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'unload_before_departure'
                ),
                0
            )::BIGINT AS unloaded_quantity

        FROM shipment_cargo_operations sco
        WHERE sco.shipment_item_id = si.id
    ) cargo ON TRUE
    WHERE si.transfer_request_source_id = v_source.id
      AND s.status <> 'cancelled'
      AND (
          TG_OP = 'INSERT'
          OR si.id IS DISTINCT FROM NEW.id
      );

    v_remaining_reserved :=
        v_remaining_reserved - v_assigned_quantity;

    IF v_remaining_reserved < NEW.planned_quantity THEN
        RAISE EXCEPTION
            'SHIPMENT_QUANTITY_EXCEEDS_UNASSIGNED_RESERVATION';
    END IF;

    RETURN NEW;
END;
$$;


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
-- 2. CREATE SHIPMENT FROM A TRANSFER REQUEST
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
    v_request_item RECORD;
    v_source RECORD;
    v_reservation RECORD;

    v_item JSONB;
    v_source_id UUID;
    v_quantity INTEGER;
    v_numeric_quantity NUMERIC;

    v_shipment_id UUID;
    v_first_source_point_id UUID;

    v_assigned_quantity BIGINT;
    v_remaining_reserved BIGINT;

    v_seen_sources UUID[] := ARRAY[]::UUID[];
BEGIN
    IF p_request_id IS NULL
       OR p_created_by IS NULL
       OR p_items IS NULL
       OR jsonb_typeof(p_items) <> 'array'
       OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'INVALID_SHIPMENT_INPUT';
    END IF;

    -- 1. Request is always locked first.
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

    IF v_request.status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_EXECUTABLE';
    END IF;

    IF v_request.request_type NOT IN ('standard', 'closure_salvage') THEN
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

    -- Validate every source before creating the shipment.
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

        v_seen_sources := array_append(v_seen_sources, v_source_id);

        -- Discover item ID without acquiring a source lock.
        SELECT trs.transfer_request_item_id
        INTO v_source
        FROM transfer_request_sources trs
        WHERE trs.id = v_source_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
        END IF;

        -- 2. Lock request item.
        SELECT
            tri.id,
            tri.transfer_request_id,
            tri.product_id
        INTO v_request_item
        FROM transfer_request_items tri
        WHERE tri.id = v_source.transfer_request_item_id
          AND tri.transfer_request_id = p_request_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
        END IF;

        -- 3. Lock source allocation.
        SELECT
            trs.id,
            trs.transfer_request_id,
            trs.transfer_request_item_id,
            trs.source_storage_point_id,
            trs.allocated_quantity,
            trs.is_active,
            trs.closure_block_id,
            trs.closure_inspection_id
        INTO v_source
        FROM transfer_request_sources trs
        WHERE trs.id = v_source_id
          AND trs.transfer_request_item_id = v_request_item.id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
        END IF;

        IF v_source.transfer_request_id <> p_request_id THEN
            RAISE EXCEPTION 'SHIPMENT_REQUEST_SOURCE_MISMATCH';
        END IF;

        IF NOT v_source.is_active THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_INACTIVE';
        END IF;

        IF v_quantity > v_source.allocated_quantity THEN
            RAISE EXCEPTION 'SHIPMENT_QUANTITY_EXCEEDS_SOURCE_ALLOCATION';
        END IF;

        -- Each shipment has one source storage point.
        IF v_first_source_point_id IS NULL THEN
            v_first_source_point_id := v_source.source_storage_point_id;
        ELSIF v_first_source_point_id
              IS DISTINCT FROM v_source.source_storage_point_id THEN
            RAISE EXCEPTION
                'SHIPMENT_ITEMS_MUST_SHARE_SOURCE_STORAGE_POINT';
        END IF;

        -- Validate source type and closure cycle.
        IF v_request.request_type = 'standard' THEN

            IF v_source.closure_block_id IS NOT NULL
               OR v_source.closure_inspection_id IS NOT NULL THEN
                RAISE EXCEPTION 'STANDARD_REQUEST_HAS_CLOSURE_SOURCE';
            END IF;

            IF NOT EXISTS (
                SELECT 1
                FROM storage_points sp
                WHERE sp.id = v_source.source_storage_point_id
                  AND sp.status <> 'closed'
            ) THEN
                RAISE EXCEPTION 'STORAGE_POINT_CLOSED';
            END IF;

        ELSE
            IF v_request.storage_point_closure_id IS NULL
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
                FROM storage_point_closure_blocks cb
                JOIN storage_point_closure_cycles cc
                    ON cc.id = cb.closure_cycle_id
                WHERE cb.id = v_source.closure_block_id
                  AND cb.closure_cycle_id =
                      v_request.storage_point_closure_id
                  AND cb.storage_point_id =
                      v_source.source_storage_point_id
                  AND cb.product_id = v_request_item.product_id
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
                  AND ci.closure_cycle_id =
                      v_request.storage_point_closure_id
                  AND ci.suitable_quantity >= v_quantity
                  AND cc.reopened_at IS NULL
            ) THEN
                RAISE EXCEPTION 'INVALID_CLOSURE_INSPECTION_SOURCE';
            END IF;
        END IF;

        -- Reservation must exist and match the source.
        SELECT
            ir.id,
            ir.reserved_quantity,
            ir.consumed_quantity,
            ir.released_quantity,
            i.storage_point_id,
            i.product_id
        INTO v_reservation
        FROM inventory_reservations ir
        JOIN inventory i
            ON i.id = ir.inventory_id
        WHERE ir.transfer_request_source_id = v_source_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'INVENTORY_RESERVATION_NOT_FOUND';
        END IF;

        IF v_reservation.storage_point_id
           IS DISTINCT FROM v_source.source_storage_point_id
           OR v_reservation.product_id
           IS DISTINCT FROM v_request_item.product_id THEN
            RAISE EXCEPTION 'RESERVATION_SOURCE_MISMATCH';
        END IF;

        v_remaining_reserved :=
            v_reservation.reserved_quantity::BIGINT
            - v_reservation.consumed_quantity::BIGINT
            - v_reservation.released_quantity::BIGINT;

        IF v_remaining_reserved < 0 THEN
            RAISE EXCEPTION 'INVALID_RESERVATION_BALANCE';
        END IF;

        -- Include all existing uncompleted shipment assignments.
        SELECT COALESCE(
            SUM(
                GREATEST(
                    si.planned_quantity::BIGINT
                    - COALESCE(cargo.loaded_quantity, 0)
                    + COALESCE(cargo.unloaded_quantity, 0),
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
            SELECT
                COALESCE(
                    SUM(sco.quantity) FILTER (
                        WHERE sco.operation_type = 'load'
                    ),
                    0
                )::BIGINT AS loaded_quantity,

                COALESCE(
                    SUM(sco.quantity) FILTER (
                        WHERE sco.operation_type = 'unload_before_departure'
                    ),
                    0
                )::BIGINT AS unloaded_quantity
            FROM shipment_cargo_operations sco
            WHERE sco.shipment_item_id = si.id
        ) cargo ON TRUE
        WHERE si.transfer_request_source_id = v_source_id
          AND s.status <> 'cancelled';

        v_remaining_reserved :=
            v_remaining_reserved - v_assigned_quantity;

        IF v_remaining_reserved < v_quantity THEN
            RAISE EXCEPTION
                'SHIPMENT_QUANTITY_EXCEEDS_UNASSIGNED_RESERVATION';
        END IF;
    END LOOP;

    -- A shipment contains one request, one destination,
    -- and one source storage point.
    INSERT INTO shipments (
        transfer_request_id,
        source_storage_point_id,
        destination_storage_point_id,
        status,
        created_by
    )
    VALUES (
        p_request_id,
        v_first_source_point_id,
        v_request.destination_storage_point_id,
        'pending',
        p_created_by
    )
    RETURNING id INTO v_shipment_id;

    -- Create shipment items. The trigger above performs
    -- the final source and reservation validation again.
    FOR v_item IN
        SELECT value
        FROM jsonb_array_elements(p_items)
    LOOP
        v_source_id := (v_item->>'source_id')::UUID;
        v_quantity := (v_item->>'quantity')::INTEGER;

        SELECT tri.product_id
        INTO v_request_item
        FROM transfer_request_sources trs
        JOIN transfer_request_items tri
            ON tri.id = trs.transfer_request_item_id
        WHERE trs.id = v_source_id
          AND trs.transfer_request_id = p_request_id;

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
            v_request_item.product_id,
            v_quantity
        );
    END LOOP;

    RETURN v_shipment_id;
END;
$$;


-- =========================================================
-- 3. VERIFY REQUIRED FUNCTIONS AND TRIGGERS
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.validate_shipment_transfer_source()'
    ) IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_SOURCE_VALIDATOR_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.create_transfer_shipment(uuid,uuid,jsonb)'
    ) IS NULL THEN
        RAISE EXCEPTION 'CREATE_TRANSFER_SHIPMENT_FUNCTION_NOT_FOUND';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_trigger t
        JOIN pg_class c
            ON c.oid = t.tgrelid
        JOIN pg_namespace n
            ON n.oid = c.relnamespace
        WHERE t.tgname = 'shipment_transfer_source_validation'
          AND c.relname = 'shipment_items'
          AND n.nspname = 'public'
          AND NOT t.tgisinternal
    ) THEN
        RAISE EXCEPTION 'SHIPMENT_SOURCE_VALIDATION_TRIGGER_NOT_FOUND';
    END IF;
END;
$$;
