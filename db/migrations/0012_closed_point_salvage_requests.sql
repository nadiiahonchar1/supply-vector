-- =========================================================
-- 0012_closed_point_salvage_requests.sql
-- =========================================================
-- Adds closure salvage transfer requests.
-- A salvage request can allocate only inspected suitable stock
-- from the closure snapshot associated with that request.
-- =========================================================


-- =========================================================
-- 1. TRANSFER REQUEST TYPE
-- =========================================================

ALTER TABLE transfer_requests
    ADD COLUMN request_type TEXT NOT NULL DEFAULT 'standard';

ALTER TABLE transfer_requests
    ADD COLUMN storage_point_closure_id UUID
        REFERENCES storage_point_closures(id)
        ON DELETE RESTRICT;

ALTER TABLE transfer_requests
    ADD CONSTRAINT transfer_requests_type_check
    CHECK (
        (
            request_type = 'standard'
            AND storage_point_closure_id IS NULL
        )
        OR
        (
            request_type = 'closure_salvage'
            AND storage_point_closure_id IS NOT NULL
        )
    );


-- =========================================================
-- 2. CLOSURE INSPECTION REFERENCE
-- =========================================================

CREATE UNIQUE INDEX storage_point_closure_inspections_id_block_uidx
    ON storage_point_closure_inspections(id, closure_block_id);


-- =========================================================
-- 3. LINK TRANSFER SOURCES TO CLOSURE BLOCKS
-- =========================================================

ALTER TABLE transfer_request_sources
    ADD COLUMN closure_block_id UUID;

ALTER TABLE transfer_request_sources
    ADD COLUMN closure_inspection_id UUID;

ALTER TABLE transfer_request_sources
    ADD CONSTRAINT transfer_request_sources_closure_reference_check
    CHECK (
        (
            closure_block_id IS NULL
            AND closure_inspection_id IS NULL
        )
        OR
        (
            closure_block_id IS NOT NULL
            AND closure_inspection_id IS NOT NULL
        )
    );

ALTER TABLE transfer_request_sources
    ADD CONSTRAINT transfer_request_sources_closure_block_fk
    FOREIGN KEY (closure_block_id)
    REFERENCES storage_point_closure_blocks(id)
    ON DELETE RESTRICT;

ALTER TABLE transfer_request_sources
    ADD CONSTRAINT transfer_request_sources_closure_inspection_fk
    FOREIGN KEY (closure_inspection_id, closure_block_id)
    REFERENCES storage_point_closure_inspections(id, closure_block_id)
    ON DELETE RESTRICT;

CREATE INDEX transfer_request_sources_closure_block_idx
    ON transfer_request_sources(closure_block_id)
    WHERE closure_block_id IS NOT NULL;

CREATE INDEX transfer_request_sources_closure_inspection_idx
    ON transfer_request_sources(closure_inspection_id)
    WHERE closure_inspection_id IS NOT NULL;


-- =========================================================
-- 4. VALIDATE CLOSURE SALVAGE SOURCES
-- =========================================================

CREATE OR REPLACE FUNCTION validate_transfer_request_closure_source()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;
    v_request_item RECORD;
    v_closure_block RECORD;
    v_inspection RECORD;

    v_allocated_quantity BIGINT;
    v_released_quantity BIGINT;
BEGIN
    IF NEW.transfer_request_item_id IS NULL
       OR NEW.transfer_request_id IS NULL
       OR NEW.source_storage_point_id IS NULL THEN
        RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_SOURCE';
    END IF;

    -- Lock order starts with the request.
    SELECT
        tr.id,
        tr.request_type,
        tr.storage_point_closure_id,
        tr.destination_storage_point_id,
        tr.status
    INTO v_request
    FROM transfer_requests tr
    WHERE tr.id = NEW.transfer_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    -- Then lock and validate the request item.
    SELECT
        tri.id,
        tri.transfer_request_id,
        tri.product_id,
        tri.requested_quantity,
        tri.cancelled_quantity
    INTO v_request_item
    FROM transfer_request_items tri
    WHERE tri.id = NEW.transfer_request_item_id
      AND tri.transfer_request_id = v_request.id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;

    IF v_request.status <> 'draft' THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_EDITABLE';
    END IF;

    IF NEW.allocated_quantity IS NULL
       OR NEW.allocated_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_SOURCE_ALLOCATION';
    END IF;

    -- Standard sources must not carry closure references.
    IF NEW.closure_block_id IS NULL
       AND NEW.closure_inspection_id IS NULL THEN

        IF v_request.request_type <> 'standard'
           OR v_request.storage_point_closure_id IS NOT NULL THEN
            RAISE EXCEPTION 'CLOSURE_SALVAGE_SOURCE_REQUIRED';
        END IF;

        RETURN NEW;
    END IF;

    IF NEW.closure_block_id IS NULL
       OR NEW.closure_inspection_id IS NULL THEN
        RAISE EXCEPTION 'INCOMPLETE_CLOSURE_SOURCE_REFERENCE';
    END IF;

    IF v_request.request_type <> 'closure_salvage'
       OR v_request.storage_point_closure_id IS NULL THEN
        RAISE EXCEPTION 'INVALID_CLOSURE_SALVAGE_REQUEST';
    END IF;

    IF NEW.source_storage_point_id =
       v_request.destination_storage_point_id THEN
        RAISE EXCEPTION 'SOURCE_EQUALS_DESTINATION';
    END IF;

    -- Lock the closure block after the request and request item.
    SELECT
        cb.id,
        cb.closure_id,
        cb.inventory_id,
        cb.product_id,
        cb.initial_quantity,
        cb.released_quantity,
        sc.storage_point_id,
        sc.reopened_at
    INTO v_closure_block
    FROM storage_point_closure_blocks cb
    JOIN storage_point_closures sc
      ON sc.id = cb.closure_id
    WHERE cb.id = NEW.closure_block_id
    FOR UPDATE OF cb, sc;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'CLOSURE_BLOCK_NOT_FOUND';
    END IF;

    IF v_closure_block.closure_id <>
       v_request.storage_point_closure_id THEN
        RAISE EXCEPTION 'CLOSURE_SOURCE_MISMATCH';
    END IF;

    IF v_closure_block.storage_point_id <>
       NEW.source_storage_point_id THEN
        RAISE EXCEPTION 'CLOSURE_SOURCE_STORAGE_POINT_MISMATCH';
    END IF;

    IF v_closure_block.product_id <>
       v_request_item.product_id THEN
        RAISE EXCEPTION 'CLOSURE_SOURCE_PRODUCT_MISMATCH';
    END IF;

    IF v_closure_block.reopened_at IS NOT NULL THEN
        RAISE EXCEPTION 'CLOSURE_ALREADY_REOPENED';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM storage_points sp
        WHERE sp.id = NEW.source_storage_point_id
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

    -- The inspection must belong to this exact closure block.
    SELECT
        ci.id,
        ci.closure_block_id,
        ci.suitable_quantity,
        ci.inspected_by
    INTO v_inspection
    FROM storage_point_closure_inspections ci
    WHERE ci.id = NEW.closure_inspection_id
      AND ci.closure_block_id = NEW.closure_block_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'CLOSURE_INSPECTION_NOT_FOUND';
    END IF;

    -- The inspector must still be an active responsible employee
    -- assigned to the source point.
    IF NOT EXISTS (
        SELECT 1
        FROM storage_point_responsibles spr
        JOIN employees e
          ON e.id = spr.employee_id
        WHERE spr.storage_point_id = v_closure_block.storage_point_id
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

    -- Sum all existing source allocations against this inspection.
    -- Cancelled requests no longer consume the inspection allowance.
    SELECT COALESCE(SUM(trs.allocated_quantity), 0)
    INTO v_allocated_quantity
    FROM transfer_request_sources trs
    JOIN transfer_requests tr
      ON tr.id = trs.transfer_request_id
    WHERE trs.closure_inspection_id = NEW.closure_inspection_id
      AND trs.id IS DISTINCT FROM NEW.id
      AND tr.status <> 'cancelled';

    -- Released quantities are no longer available for salvage.
    SELECT COALESCE(SUM(m.quantity), 0)
    INTO v_released_quantity
    FROM storage_point_closure_block_movements m
    WHERE m.inspection_id = NEW.closure_inspection_id
      AND m.movement_type = 'release';

    IF v_allocated_quantity
       + v_released_quantity
       + NEW.allocated_quantity
       > v_inspection.suitable_quantity THEN
        RAISE EXCEPTION 'INSUFFICIENT_INSPECTED_SALVAGE_QUANTITY';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER transfer_request_closure_source_validation
BEFORE INSERT OR UPDATE OF
    transfer_request_id,
    transfer_request_item_id,
    source_storage_point_id,
    allocated_quantity,
    closure_block_id,
    closure_inspection_id
ON transfer_request_sources
FOR EACH ROW
EXECUTE FUNCTION validate_transfer_request_closure_source();


-- =========================================================
-- 5. PREVENT REQUEST TYPE CHANGES AFTER SOURCES ARE DEFINED
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_transfer_request_type_change()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF OLD.request_type IS DISTINCT FROM NEW.request_type
       OR OLD.storage_point_closure_id
          IS DISTINCT FROM NEW.storage_point_closure_id THEN

        IF OLD.status <> 'draft' THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_TYPE_IMMUTABLE';
        END IF;

        IF EXISTS (
            SELECT 1
            FROM transfer_request_sources trs
            WHERE trs.transfer_request_id = OLD.id
        ) THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCES_ALREADY_DEFINED';
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER transfer_request_type_immutability
BEFORE UPDATE OF request_type, storage_point_closure_id
ON transfer_requests
FOR EACH ROW
EXECUTE FUNCTION prevent_transfer_request_type_change();