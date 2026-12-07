-- =========================================================
-- 0014_closed_point_salvage_shipments.sql
-- =========================================================
-- Validates shipment source consistency, protects shipment
-- routing fields and creates shipments from approved requests.
-- Supports standard and closure-salvage requests.
-- =========================================================


-- =========================================================
-- 1. VALIDATE SHIPMENT ITEM SOURCE
-- =========================================================

CREATE OR REPLACE FUNCTION validate_shipment_item()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_shipment RECORD;
    v_source RECORD;
    v_closure RECORD;
    v_inspection RECORD;
BEGIN
    -- Read shipment identifiers without locking the shipment.
    SELECT
        s.id,
        s.transfer_request_id,
        s.source_storage_point_id,
        s.destination_storage_point_id
    INTO v_shipment
    FROM shipments s
    WHERE s.id = NEW.shipment_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_NOT_FOUND';
    END IF;

    -- Canonical lock order:
    -- request -> request item -> source -> shipment.
    PERFORM 1
    FROM transfer_requests tr
    WHERE tr.id = v_shipment.transfer_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    SELECT
        trs.id AS source_id,
        trs.transfer_request_id,
        trs.transfer_request_item_id,
        trs.source_storage_point_id,
        trs.allocated_quantity,
        trs.closure_block_id,
        trs.closure_inspection_id,
        tri.product_id,
        tr.destination_storage_point_id,
        tr.request_type,
        tr.storage_point_closure_id,
        tr.status AS request_status
    INTO v_source
    FROM transfer_request_sources trs
    JOIN transfer_request_items tri
      ON tri.id = trs.transfer_request_item_id
     AND tri.transfer_request_id = trs.transfer_request_id
    JOIN transfer_requests tr
      ON tr.id = trs.transfer_request_id
    WHERE trs.id = NEW.transfer_request_source_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    IF v_source.transfer_request_id <>
       v_shipment.transfer_request_id THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_SOURCE_MISMATCH';
    END IF;

    PERFORM 1
    FROM transfer_request_items
    WHERE id = v_source.transfer_request_item_id
      AND transfer_request_id = v_source.transfer_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;

    PERFORM 1
    FROM transfer_request_sources
    WHERE id = v_source.source_id
      AND transfer_request_id = v_source.transfer_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    -- Lock shipment only after its request context.
    PERFORM 1
    FROM shipments
    WHERE id = NEW.shipment_id
      AND transfer_request_id = v_shipment.transfer_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_MISMATCH';
    END IF;

    IF v_source.source_storage_point_id <>
       v_shipment.source_storage_point_id
       OR v_source.destination_storage_point_id <>
          v_shipment.destination_storage_point_id THEN
        RAISE EXCEPTION 'SHIPMENT_STORAGE_POINT_MISMATCH';
    END IF;

    IF v_source.product_id <> NEW.product_id THEN
        RAISE EXCEPTION 'SHIPMENT_PRODUCT_MISMATCH';
    END IF;

    IF v_source.request_status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_EXECUTABLE';
    END IF;

    IF NEW.planned_quantity IS NULL
       OR NEW.planned_quantity <= 0
       OR NEW.planned_quantity > v_source.allocated_quantity THEN
        RAISE EXCEPTION 'INVALID_SHIPMENT_QUANTITY';
    END IF;

    IF v_source.request_type = 'standard' THEN

        IF v_source.storage_point_closure_id IS NOT NULL
           OR v_source.closure_block_id IS NOT NULL
           OR v_source.closure_inspection_id IS NOT NULL THEN
            RAISE EXCEPTION 'STANDARD_REQUEST_CANNOT_USE_CLOSURE_SOURCE';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM storage_points sp
            WHERE sp.id = v_source.source_storage_point_id
              AND sp.status IN ('active', 'unavailable')
        ) THEN
            RAISE EXCEPTION 'CLOSED_STORAGE_POINT_REQUIRES_SALVAGE_REQUEST';
        END IF;

    ELSIF v_source.request_type = 'closure_salvage' THEN

        IF v_source.storage_point_closure_id IS NULL
           OR v_source.closure_block_id IS NULL
           OR v_source.closure_inspection_id IS NULL THEN
            RAISE EXCEPTION 'CLOSURE_SALVAGE_SOURCE_REQUIRED';
        END IF;

        SELECT
            cb.id,
            cb.closure_id,
            cb.inventory_id,
            cb.product_id,
            sc.storage_point_id,
            sc.reopened_at
        INTO v_closure
        FROM storage_point_closure_blocks cb
        JOIN storage_point_closures sc
          ON sc.id = cb.closure_id
        WHERE cb.id = v_source.closure_block_id
        FOR KEY SHARE OF cb, sc;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'CLOSURE_BLOCK_NOT_FOUND';
        END IF;

        IF v_closure.closure_id <>
           v_source.storage_point_closure_id
           OR v_closure.storage_point_id <>
              v_source.source_storage_point_id
           OR v_closure.product_id <> v_source.product_id THEN
            RAISE EXCEPTION 'CLOSURE_SHIPMENT_SOURCE_MISMATCH';
        END IF;

        IF v_closure.reopened_at IS NOT NULL THEN
            RAISE EXCEPTION 'CLOSURE_CYCLE_NOT_ACTIVE';
        END IF;

        SELECT
            ci.id,
            ci.closure_block_id,
            ci.suitable_quantity
        INTO v_inspection
        FROM storage_point_closure_inspections ci
        WHERE ci.id = v_source.closure_inspection_id
          AND ci.closure_block_id = v_source.closure_block_id
        FOR KEY SHARE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'CLOSURE_INSPECTION_NOT_FOUND';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM storage_points sp
            WHERE sp.id = v_source.source_storage_point_id
              AND sp.status = 'closed'
        ) THEN
            RAISE EXCEPTION 'CLOSURE_SOURCE_NOT_CLOSED';
        END IF;

        IF v_source.allocated_quantity > v_inspection.suitable_quantity THEN
            RAISE EXCEPTION 'SOURCE_ALLOCATION_EXCEEDS_INSPECTED_QUANTITY';
        END IF;

    ELSE
        RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_TYPE';
    END IF;

    RETURN NEW;
END;
$$;


-- =========================================================
-- 2. PREVENT SHIPMENT REQUEST AND ROUTE REASSIGNMENT
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_shipment_request_reassignment()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF OLD.transfer_request_id IS DISTINCT FROM NEW.transfer_request_id
       OR OLD.source_storage_point_id IS DISTINCT FROM NEW.source_storage_point_id
       OR OLD.destination_storage_point_id IS DISTINCT FROM NEW.destination_storage_point_id THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_AND_ROUTE_IMMUTABLE';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER shipment_request_reassignment_guard
BEFORE UPDATE OF
    transfer_request_id,
    source_storage_point_id,
    destination_storage_point_id
ON shipments
FOR EACH ROW
EXECUTE FUNCTION prevent_shipment_request_reassignment();


-- =========================================================
-- 3. CREATE A SHIPMENT FROM A TRANSFER REQUEST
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
    v_source RECORD;
    v_reservation RECORD;

    v_source_id UUID;
    v_source_point_id UUID;
    v_first_source_point_id UUID;

    v_quantity INTEGER;
    v_numeric_quantity NUMERIC;

    v_shipment_id UUID;
    v_assigned_quantity BIGINT;
    v_available_reservation BIGINT;

    v_seen_sources UUID[] := ARRAY[]::UUID[];
BEGIN
    IF p_request_id IS NULL
       OR p_created_by IS NULL
       OR p_items IS NULL
       OR jsonb_typeof(p_items) <> 'array'
       OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'INVALID_SHIPMENT_INPUT';
    END IF;

    -- Request is always the first locked entity.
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

    IF NOT EXISTS (
        SELECT 1
        FROM users u
        WHERE u.id = p_created_by
          AND u.is_active = TRUE
          AND u.deleted_at IS NULL
    ) THEN
        RAISE EXCEPTION 'ACTIVE_USER_REQUIRED';
    END IF;

    -- Validate all sources and lock their request context before
    -- creating the shipment.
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
        EXCEPTION
            WHEN invalid_text_representation
              OR numeric_value_out_of_range THEN
                RAISE EXCEPTION 'INVALID_SHIPMENT_ITEM';
        END;

        IF v_source_id IS NULL
           OR v_numeric_quantity IS NULL
           OR v_numeric_quantity <= 0
           OR v_numeric_quantity <> TRUNC(v_numeric_quantity)
           OR v_numeric_quantity > 2147483647 THEN
            RAISE EXCEPTION 'INVALID_SHIPMENT_ITEM';
        END IF;

        v_quantity := v_numeric_quantity::INTEGER;

        IF v_source_id = ANY(v_seen_sources) THEN
            RAISE EXCEPTION 'DUPLICATE_SHIPMENT_SOURCE';
        END IF;

        v_seen_sources := array_append(v_seen_sources, v_source_id);

        SELECT
            trs.id,
            trs.transfer_request_id,
            trs.transfer_request_item_id,
            trs.source_storage_point_id,
            trs.allocated_quantity,
            tri.product_id
        INTO v_source
        FROM transfer_request_sources trs
        JOIN transfer_request_items tri
          ON tri.id = trs.transfer_request_item_id
         AND tri.transfer_request_id = trs.transfer_request_id
        WHERE trs.id = v_source_id;

        IF NOT FOUND
           OR v_source.transfer_request_id <> p_request_id THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
        END IF;

        -- Lock item before source.
        PERFORM 1
        FROM transfer_request_items
        WHERE id = v_source.transfer_request_item_id
          AND transfer_request_id = p_request_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
        END IF;

        PERFORM 1
        FROM transfer_request_sources
        WHERE id = v_source_id
          AND transfer_request_id = p_request_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
        END IF;

        -- One shipment has one source storage point.
        IF v_first_source_point_id IS NULL THEN
            v_first_source_point_id := v_source.source_storage_point_id;
        ELSIF v_first_source_point_id <>
              v_source.source_storage_point_id THEN
            RAISE EXCEPTION 'SHIPMENT_CANNOT_MIX_SOURCE_STORAGE_POINTS';
        END IF;

        -- Lock the reservation after the request item and source.
        SELECT
            ir.id,
            ir.inventory_id,
            ir.reserved_quantity,
            ir.consumed_quantity,
            ir.released_quantity
        INTO v_reservation
        FROM inventory_reservations ir
        WHERE ir.transfer_request_source_id = v_source_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'INVENTORY_RESERVATION_NOT_FOUND';
        END IF;

        IF v_reservation.reserved_quantity
           - v_reservation.consumed_quantity
           - v_reservation.released_quantity < 0 THEN
            RAISE EXCEPTION 'INVALID_RESERVATION_BALANCE';
        END IF;

        v_available_reservation :=
            v_reservation.reserved_quantity::BIGINT
            - v_reservation.consumed_quantity::BIGINT
            - v_reservation.released_quantity::BIGINT;

        -- Planned quantities in pending shipments are assigned but
        -- have not yet consumed the reservation.
        SELECT COALESCE(SUM(si.planned_quantity), 0)
        INTO v_assigned_quantity
        FROM shipment_items si
        JOIN shipments s
          ON s.id = si.shipment_id
        WHERE si.transfer_request_source_id = v_source_id
          AND s.status = 'pending';

        v_available_reservation :=
            v_available_reservation - v_assigned_quantity;

        IF v_quantity > v_available_reservation THEN
            RAISE EXCEPTION 'SHIPMENT_QUANTITY_EXCEEDS_UNASSIGNED_RESERVATION';
        END IF;

        IF v_quantity > v_source.allocated_quantity THEN
            RAISE EXCEPTION 'SHIPMENT_QUANTITY_EXCEEDS_SOURCE_ALLOCATION';
        END IF;
    END LOOP;

    IF v_first_source_point_id IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_SOURCE_REQUIRED';
    END IF;

    IF v_first_source_point_id = v_request.destination_storage_point_id THEN
        RAISE EXCEPTION 'SOURCE_EQUALS_DESTINATION';
    END IF;

    -- Create one shipment for the validated source point.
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
    RETURNING id
    INTO v_shipment_id;

    -- Add shipment items. The existing validate_shipment_item()
    -- trigger also validates the request/source relationship.
    FOR v_item IN
        SELECT value
        FROM jsonb_array_elements(p_items)
    LOOP
        v_source_id := (v_item->>'source_id')::UUID;
        v_quantity := (v_item->>'quantity')::NUMERIC::INTEGER;

        SELECT tri.product_id
        INTO v_source
        FROM transfer_request_sources trs
        JOIN transfer_request_items tri
          ON tri.id = trs.transfer_request_item_id
         AND tri.transfer_request_id = trs.transfer_request_id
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
-- 4. VERIFY REQUIRED FUNCTIONS AND RELATIONSHIPS
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure('public.validate_shipment_item()') IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_VALIDATOR_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.prevent_shipment_request_reassignment()'
    ) IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_REASSIGNMENT_GUARD_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.create_transfer_shipment(uuid,uuid,jsonb)'
    ) IS NULL THEN
        RAISE EXCEPTION 'CREATE_TRANSFER_SHIPMENT_FUNCTION_NOT_FOUND';
    END IF;
END;
$$;