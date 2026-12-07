-- =========================================================
-- 0013_special_salvage_reservations.sql
-- =========================================================
-- Validates reservation/source consistency for standard and
-- closure-salvage transfer requests.
-- =========================================================


-- =========================================================
-- 1. VALIDATE RESERVATION SOURCE CONSISTENCY
-- =========================================================

CREATE OR REPLACE FUNCTION validate_inventory_reservation_source()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_source RECORD;
    v_inventory RECORD;
    v_closure RECORD;
    v_inspection RECORD;
BEGIN
    IF NEW.transfer_request_source_id IS NULL THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_REQUIRED';
    END IF;

    IF NEW.inventory_id IS NULL THEN
        RAISE EXCEPTION 'INVENTORY_REQUIRED';
    END IF;

    IF NEW.reserved_quantity IS NULL
       OR NEW.reserved_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_QUANTITY';
    END IF;

    -- Resolve request context. The source, item and request are
    -- locked in canonical order.
    SELECT
        tr.id AS request_id,
        tr.status AS request_status,
        tr.request_type,
        tr.storage_point_closure_id,
        tr.destination_storage_point_id,
        tri.id AS request_item_id,
        tri.transfer_request_id,
        tri.product_id,
        tri.requested_quantity,
        tri.cancelled_quantity,
        trs.id AS source_id,
        trs.source_storage_point_id,
        trs.allocated_quantity,
        trs.closure_block_id,
        trs.closure_inspection_id
    INTO v_source
    FROM transfer_requests tr
    JOIN transfer_request_items tri
      ON tri.transfer_request_id = tr.id
    JOIN transfer_request_sources trs
      ON trs.transfer_request_item_id = tri.id
    WHERE trs.id = NEW.transfer_request_source_id
    FOR UPDATE OF tr;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    PERFORM 1
    FROM transfer_request_items
    WHERE id = v_source.request_item_id
    FOR UPDATE;

    PERFORM 1
    FROM transfer_request_sources
    WHERE id = v_source.source_id
    FOR UPDATE;

    IF v_source.request_status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_APPROVED';
    END IF;

    -- Lock source inventory only after request context.
    SELECT
        i.id,
        i.storage_point_id,
        i.product_id
    INTO v_inventory
    FROM inventory i
    WHERE i.id = NEW.inventory_id
    FOR KEY SHARE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_NOT_FOUND';
    END IF;

    IF v_inventory.storage_point_id <>
       v_source.source_storage_point_id
       OR v_inventory.product_id <> v_source.product_id THEN
        RAISE EXCEPTION 'RESERVATION_INVENTORY_SOURCE_MISMATCH';
    END IF;

    IF NEW.reserved_quantity > v_source.allocated_quantity THEN
        RAISE EXCEPTION 'RESERVATION_EXCEEDS_SOURCE_ALLOCATION';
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
            cb.initial_quantity,
            cb.released_quantity,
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
           OR v_closure.product_id <> v_source.product_id
           OR v_closure.inventory_id <> NEW.inventory_id THEN
            RAISE EXCEPTION 'CLOSURE_RESERVATION_SOURCE_MISMATCH';
        END IF;

        IF v_closure.reopened_at IS NOT NULL THEN
            RAISE EXCEPTION 'CLOSURE_CYCLE_NOT_ACTIVE';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM storage_point_closures c
            WHERE c.id = v_source.storage_point_closure_id
              AND c.storage_point_id = v_source.source_storage_point_id
              AND c.reopened_at IS NULL
        ) THEN
            RAISE EXCEPTION 'CLOSURE_CYCLE_NOT_ACTIVE';
        END IF;

        SELECT
            ci.id,
            ci.closure_block_id,
            ci.suitable_quantity,
            ci.inspected_by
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
            FROM storage_point_responsibles spr
            JOIN employees e
              ON e.id = spr.employee_id
            WHERE spr.storage_point_id = v_source.source_storage_point_id
              AND spr.employee_id = v_inspection.inspected_by
              AND spr.valid_from <= CURRENT_DATE
              AND (
                  spr.valid_until IS NULL
                  OR spr.valid_until >= CURRENT_DATE
              )
              AND e.is_active = TRUE
        ) THEN
            RAISE EXCEPTION 'CLOSURE_INSPECTOR_NOT_ACTIVE_RESPONSIBLE';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM storage_points sp
            WHERE sp.id = v_source.source_storage_point_id
              AND sp.status = 'closed'
        ) THEN
            RAISE EXCEPTION 'CLOSURE_SOURCE_NOT_CLOSED';
        END IF;

        -- The reservation must fit the inspected suitable balance.
        -- Existing reservations are accounted for by the source
        -- allocation and closure-salvage approval rules.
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
-- 2. ATTACH SOURCE VALIDATION TO RESERVATIONS
-- =========================================================

CREATE TRIGGER inventory_reservation_source_validation
BEFORE INSERT OR UPDATE OF
    inventory_id,
    transfer_request_source_id,
    reserved_quantity
ON inventory_reservations
FOR EACH ROW
EXECUTE FUNCTION validate_inventory_reservation_source();


-- =========================================================
-- 3. PREVENT RESERVATION SOURCE REASSIGNMENT
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_inventory_reservation_source_reassignment()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF OLD.transfer_request_source_id
       IS DISTINCT FROM NEW.transfer_request_source_id THEN
        RAISE EXCEPTION 'RESERVATION_SOURCE_IMMUTABLE';
    END IF;

    IF OLD.inventory_id IS DISTINCT FROM NEW.inventory_id THEN
        RAISE EXCEPTION 'RESERVATION_INVENTORY_IMMUTABLE';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER inventory_reservation_source_immutability
BEFORE UPDATE OF transfer_request_source_id, inventory_id
ON inventory_reservations
FOR EACH ROW
EXECUTE FUNCTION prevent_inventory_reservation_source_reassignment();


-- =========================================================
-- 4. PREVENT RESERVATION QUANTITY FROM EXCEEDING SOURCE
-- =========================================================

CREATE OR REPLACE FUNCTION validate_reservation_source_capacity()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_allocated_quantity BIGINT;
    v_other_reserved_quantity BIGINT;
    v_new_remaining_quantity BIGINT;
BEGIN
    SELECT trs.allocated_quantity
    INTO v_allocated_quantity
    FROM transfer_request_sources trs
    WHERE trs.id = NEW.transfer_request_source_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    v_new_remaining_quantity :=
        NEW.reserved_quantity::BIGINT
        - NEW.consumed_quantity::BIGINT
        - NEW.released_quantity::BIGINT;

    IF v_new_remaining_quantity < 0 THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_BALANCE';
    END IF;

    SELECT COALESCE(
        SUM(
            ir.reserved_quantity::BIGINT
            - ir.consumed_quantity::BIGINT
            - ir.released_quantity::BIGINT
        ),
        0
    )
    INTO v_other_reserved_quantity
    FROM inventory_reservations ir
    WHERE ir.transfer_request_source_id = NEW.transfer_request_source_id
      AND ir.id IS DISTINCT FROM NEW.id;

    IF v_other_reserved_quantity + v_new_remaining_quantity >
       v_allocated_quantity THEN
        RAISE EXCEPTION 'RESERVATIONS_EXCEED_SOURCE_ALLOCATION';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER inventory_reservation_source_capacity
BEFORE INSERT OR UPDATE OF
    reserved_quantity,
    consumed_quantity,
    released_quantity
ON inventory_reservations
FOR EACH ROW
EXECUTE FUNCTION validate_reservation_source_capacity();