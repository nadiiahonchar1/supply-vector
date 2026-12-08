
BEGIN;

-- =========================================================
-- 1. MAKE CLOSURE CYCLE THE REQUEST REFERENCE
-- =========================================================

-- Keep the existing column name for compatibility with
-- earlier request lifecycle migrations. Its meaning is now
-- the ID of storage_point_closure_cycles.

DO $$
DECLARE
    v_constraint RECORD;
BEGIN
    FOR v_constraint IN
        SELECT c.conname
        FROM pg_constraint c
        JOIN pg_attribute a
          ON a.attrelid = c.conrelid
         AND a.attnum = ANY(c.conkey)
        JOIN pg_class referenced_table
          ON referenced_table.oid = c.confrelid
        WHERE c.conrelid = 'transfer_requests'::regclass
          AND c.contype = 'f'
          AND a.attname = 'storage_point_closure_id'
          AND referenced_table.relname = 'storage_point_closures'
    LOOP
        EXECUTE format(
            'ALTER TABLE transfer_requests DROP CONSTRAINT %I',
            v_constraint.conname
        );
    END LOOP;
END;
$$;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint
        WHERE conrelid = 'transfer_requests'::regclass
          AND conname = 'transfer_requests_closure_cycle_fk'
    ) THEN
        ALTER TABLE transfer_requests
            ADD CONSTRAINT transfer_requests_closure_cycle_fk
            FOREIGN KEY (storage_point_closure_id)
            REFERENCES storage_point_closure_cycles(id)
            ON DELETE RESTRICT;
    END IF;
END;
$$;


-- =========================================================
-- 2. VALIDATE CLOSURE SALVAGE SOURCES
-- =========================================================

CREATE OR REPLACE FUNCTION validate_transfer_request_closure_source()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;
    v_request_item RECORD;
    v_point RECORD;
    v_cycle RECORD;
    v_closure_block RECORD;
    v_inspection RECORD;

    v_inspection_allocated_quantity BIGINT;
    v_inspection_released_quantity BIGINT;
    v_block_allocated_quantity BIGINT;
    v_remaining_block_quantity BIGINT;
BEGIN
    IF NEW.transfer_request_id IS NULL
       OR NEW.transfer_request_item_id IS NULL
       OR NEW.source_storage_point_id IS NULL THEN
        RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_SOURCE';
    END IF;

    IF NEW.allocated_quantity IS NULL
       OR NEW.allocated_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_SOURCE_ALLOCATION';
    END IF;

    -- Lock order:
    -- request -> request item -> storage point
    -- -> closure cycle -> closure block -> inspection.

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

    SELECT
        tri.id,
        tri.transfer_request_id,
        tri.product_id,
        tri.requested_quantity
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

    IF NEW.source_storage_point_id =
       v_request.destination_storage_point_id THEN
        RAISE EXCEPTION 'SOURCE_EQUALS_DESTINATION';
    END IF;

    -- A standard request cannot reference closure data.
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

    -- Lock the source point before the closure cycle.
    SELECT
        sp.id,
        sp.status
    INTO v_point
    FROM storage_points sp
    WHERE sp.id = NEW.source_storage_point_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'STORAGE_POINT_NOT_FOUND';
    END IF;

    IF v_point.status <> 'closed' THEN
        RAISE EXCEPTION 'CLOSURE_SOURCE_NOT_CLOSED';
    END IF;

    -- The request's closure reference is a cycle ID.
    SELECT
        c.id,
        c.storage_point_id,
        c.reopened_at
    INTO v_cycle
    FROM storage_point_closure_cycles c
    WHERE c.id = v_request.storage_point_closure_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'CLOSURE_CYCLE_NOT_FOUND';
    END IF;

    IF v_cycle.storage_point_id <> v_point.id THEN
        RAISE EXCEPTION 'CLOSURE_SOURCE_MISMATCH';
    END IF;

    IF v_cycle.reopened_at IS NOT NULL THEN
        RAISE EXCEPTION 'CLOSURE_CYCLE_NOT_ACTIVE';
    END IF;

    -- Lock the closure block after the point and cycle.
    SELECT
        cb.id,
        cb.closure_cycle_id,
        cb.storage_point_id,
        cb.inventory_id,
        cb.product_id,
        cb.initial_quantity,
        cb.released_quantity
    INTO v_closure_block
    FROM storage_point_closure_blocks cb
    WHERE cb.id = NEW.closure_block_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'CLOSURE_BLOCK_NOT_FOUND';
    END IF;

    IF v_closure_block.closure_cycle_id
           IS DISTINCT FROM v_cycle.id
       OR v_closure_block.storage_point_id
           IS DISTINCT FROM v_point.id
       OR v_closure_block.product_id
           IS DISTINCT FROM v_request_item.product_id THEN
        RAISE EXCEPTION 'CLOSURE_SOURCE_MISMATCH';
    END IF;

    -- Destination must not be closed.
    IF NOT EXISTS (
        SELECT 1
        FROM storage_points sp
        WHERE sp.id = v_request.destination_storage_point_id
          AND sp.status <> 'closed'
    ) THEN
        RAISE EXCEPTION 'DESTINATION_NOT_AVAILABLE';
    END IF;

    -- Lock the inspection after its closure block.
    SELECT
        ci.id,
        ci.closure_block_id,
        ci.closure_cycle_id,
        ci.inspected_quantity,
        ci.suitable_quantity
    INTO v_inspection
    FROM storage_point_closure_inspections ci
    WHERE ci.id = NEW.closure_inspection_id
      AND ci.closure_block_id = NEW.closure_block_id
      AND ci.closure_cycle_id = v_cycle.id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'CLOSURE_INSPECTION_NOT_FOUND';
    END IF;

    IF v_inspection.inspected_quantity IS NULL
       OR v_inspection.inspected_quantity <= 0
       OR v_inspection.suitable_quantity IS NULL
       OR v_inspection.suitable_quantity < 0
       OR v_inspection.suitable_quantity >
          v_inspection.inspected_quantity THEN
        RAISE EXCEPTION 'INVALID_INSPECTION_SUITABLE_QUANTITY';
    END IF;

    -- Do not allocate stock already allocated to another
    -- active salvage source or already released from the
    -- closure block after inspection.
    SELECT COALESCE(SUM(trs.allocated_quantity), 0)
    INTO v_inspection_allocated_quantity
    FROM transfer_request_sources trs
    JOIN transfer_request_items tri
      ON tri.id = trs.transfer_request_item_id
    JOIN transfer_requests tr
      ON tr.id = tri.transfer_request_id
    WHERE trs.closure_inspection_id = NEW.closure_inspection_id
      AND trs.is_active = TRUE
      AND trs.id IS DISTINCT FROM NEW.id
      AND tr.status NOT IN ('cancelled', 'rejected');

    SELECT COALESCE(SUM(m.quantity), 0)
    INTO v_inspection_released_quantity
    FROM storage_point_closure_block_movements m
    WHERE m.inspection_id = NEW.closure_inspection_id
      AND m.movement_type = 'release';

    IF v_inspection_allocated_quantity
       + v_inspection_released_quantity
       + NEW.allocated_quantity
       > v_inspection.suitable_quantity THEN
        RAISE EXCEPTION 'INSUFFICIENT_INSPECTED_SALVAGE_QUANTITY';
    END IF;

    -- Also enforce the remaining quantity of the whole
    -- closure block, regardless of which inspection it came from.
    SELECT COALESCE(SUM(trs.allocated_quantity), 0)
    INTO v_block_allocated_quantity
    FROM transfer_request_sources trs
    JOIN transfer_request_items tri
      ON tri.id = trs.transfer_request_item_id
    JOIN transfer_requests tr
      ON tr.id = tri.transfer_request_id
    WHERE trs.closure_block_id = NEW.closure_block_id
      AND trs.is_active = TRUE
      AND trs.id IS DISTINCT FROM NEW.id
      AND tr.status NOT IN ('cancelled', 'rejected');

    v_remaining_block_quantity :=
        v_closure_block.initial_quantity::BIGINT
        - v_closure_block.released_quantity::BIGINT;

    IF v_remaining_block_quantity < 0 THEN
        RAISE EXCEPTION 'INVALID_CLOSURE_BLOCK_BALANCE';
    END IF;

    IF v_block_allocated_quantity + NEW.allocated_quantity
       > v_remaining_block_quantity THEN
        RAISE EXCEPTION 'SALVAGE_QUANTITY_EXCEEDS_REMAINING_BLOCK';
    END IF;

    RETURN NEW;
END;
$$;


-- =========================================================
-- 3. VALIDATE SOURCE STORAGE POINT
-- =========================================================

CREATE OR REPLACE FUNCTION validate_transfer_request_source_point()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;
    v_request_item RECORD;
    v_point RECORD;
BEGIN
    IF NEW.transfer_request_id IS NULL
       OR NEW.transfer_request_item_id IS NULL
       OR NEW.source_storage_point_id IS NULL THEN
        RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_SOURCE';
    END IF;

    -- Keep the same request-first lock order as the
    -- closure source validation trigger.
    SELECT
        tr.id,
        tr.status,
        tr.destination_storage_point_id,
        tr.request_type
    INTO v_request
    FROM transfer_requests tr
    WHERE tr.id = NEW.transfer_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    SELECT tri.id
    INTO v_request_item
    FROM transfer_request_items tri
    WHERE tri.id = NEW.transfer_request_item_id
      AND tri.transfer_request_id = v_request.id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;

    IF v_request.status NOT IN (
        'draft',
        'approved',
        'in_progress'
    ) THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_EDITABLE';
    END IF;

    IF NEW.source_storage_point_id =
       v_request.destination_storage_point_id THEN
        RAISE EXCEPTION 'SOURCE_EQUALS_DESTINATION';
    END IF;

    SELECT
        sp.id,
        sp.status
    INTO v_point
    FROM storage_points sp
    WHERE sp.id = NEW.source_storage_point_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'STORAGE_POINT_NOT_FOUND';
    END IF;

    IF v_point.status = 'closed' THEN
        IF v_request.request_type <> 'closure_salvage'
           OR NEW.closure_block_id IS NULL
           OR NEW.closure_inspection_id IS NULL THEN
            RAISE EXCEPTION 'STORAGE_POINT_CLOSED';
        END IF;
    END IF;

    IF v_point.status = 'unavailable'
       AND v_request.request_type = 'closure_salvage' THEN
        RAISE EXCEPTION 'CLOSURE_SALVAGE_SOURCE_NOT_CLOSED';
    END IF;

    RETURN NEW;
END;
$$;


-- =========================================================
-- 4. ATTACH SOURCE VALIDATION TRIGGERS
-- =========================================================

DROP TRIGGER IF EXISTS transfer_request_closure_source_validation
ON transfer_request_sources;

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


DROP TRIGGER IF EXISTS transfer_request_source_point_validation
ON transfer_request_sources;

CREATE TRIGGER transfer_request_source_point_validation
BEFORE INSERT OR UPDATE OF
    transfer_request_id,
    transfer_request_item_id,
    source_storage_point_id,
    closure_block_id,
    closure_inspection_id
ON transfer_request_sources
FOR EACH ROW
EXECUTE FUNCTION validate_transfer_request_source_point();


-- =========================================================
-- 5. PREVENT REQUEST TYPE OR CYCLE CHANGES AFTER SOURCES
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

    IF NEW.request_type = 'standard'
       AND NEW.storage_point_closure_id IS NOT NULL THEN
        RAISE EXCEPTION 'STANDARD_REQUEST_CANNOT_REFERENCE_CLOSURE';
    END IF;

    IF NEW.request_type = 'closure_salvage'
       AND NEW.storage_point_closure_id IS NULL THEN
        RAISE EXCEPTION 'CLOSURE_SALVAGE_CYCLE_REQUIRED';
    END IF;

    RETURN NEW;
END;
$$;


DROP TRIGGER IF EXISTS transfer_request_type_immutability
ON transfer_requests;

CREATE TRIGGER transfer_request_type_immutability
BEFORE UPDATE OF request_type, storage_point_closure_id
ON transfer_requests
FOR EACH ROW
EXECUTE FUNCTION prevent_transfer_request_type_change();


-- =========================================================
-- 6. CLOSURE SALVAGE SOURCE AVAILABILITY
-- =========================================================

CREATE OR REPLACE VIEW v_transfer_request_closure_source_availability AS
SELECT
    cb.id AS closure_block_id,
    cb.closure_cycle_id,
    cb.storage_point_id,
    cb.inventory_id,
    cb.product_id,

    ci.id AS closure_inspection_id,
    ci.inspected_quantity,
    ci.suitable_quantity,

    cb.initial_quantity,
    cb.released_quantity,

    (
        cb.initial_quantity::BIGINT
        - cb.released_quantity::BIGINT
    ) AS remaining_block_quantity,

    COALESCE(allocations.block_allocated_quantity, 0)
        AS block_allocated_quantity,

    COALESCE(inspection_allocations.inspection_allocated_quantity, 0)
        AS inspection_allocated_quantity,

    COALESCE(releases.inspection_released_quantity, 0)
        AS inspection_released_quantity,

    GREATEST(
        LEAST(
            ci.suitable_quantity::BIGINT
                - COALESCE(
                    inspection_allocations.inspection_allocated_quantity,
                    0
                )
                - COALESCE(
                    releases.inspection_released_quantity,
                    0
                ),

            cb.initial_quantity::BIGINT
                - cb.released_quantity::BIGINT
                - COALESCE(
                    allocations.block_allocated_quantity,
                    0
                )
        ),
        0
    ) AS available_for_salvage

FROM storage_point_closure_blocks cb

JOIN storage_point_closure_cycles cc
    ON cc.id = cb.closure_cycle_id
   AND cc.reopened_at IS NULL

JOIN storage_points sp
    ON sp.id = cb.storage_point_id
   AND sp.status = 'closed'

JOIN storage_point_closure_inspections ci
    ON ci.closure_block_id = cb.id
   AND ci.closure_cycle_id = cb.closure_cycle_id

LEFT JOIN LATERAL (
    SELECT
        COALESCE(SUM(trs.allocated_quantity), 0)::BIGINT
            AS block_allocated_quantity
    FROM transfer_request_sources trs
    JOIN transfer_requests tr
        ON tr.id = trs.transfer_request_id
    WHERE trs.closure_block_id = cb.id
      AND trs.is_active = TRUE
      AND tr.status NOT IN ('cancelled', 'rejected')
) allocations ON TRUE

LEFT JOIN LATERAL (
    SELECT
        COALESCE(SUM(trs.allocated_quantity), 0)::BIGINT
            AS inspection_allocated_quantity
    FROM transfer_request_sources trs
    JOIN transfer_requests tr
        ON tr.id = trs.transfer_request_id
    WHERE trs.closure_inspection_id = ci.id
      AND trs.is_active = TRUE
      AND tr.status NOT IN ('cancelled', 'rejected')
) inspection_allocations ON TRUE

LEFT JOIN LATERAL (
    SELECT
        COALESCE(SUM(m.quantity), 0)::BIGINT
            AS inspection_released_quantity
    FROM storage_point_closure_block_movements m
    WHERE m.inspection_id = ci.id
      AND m.movement_type = 'release'
) releases ON TRUE

WHERE cb.initial_quantity > cb.released_quantity;


-- =========================================================
-- 7. CLOSURE SALVAGE SOURCE INTEGRITY
-- =========================================================

CREATE OR REPLACE VIEW v_transfer_request_closure_source_issues AS
SELECT
    trs.id AS transfer_request_source_id,
    trs.transfer_request_id,
    trs.transfer_request_item_id,
    trs.source_storage_point_id,
    trs.closure_block_id,
    trs.closure_inspection_id,
    trs.allocated_quantity,

    tr.request_type,
    tr.storage_point_closure_id,

    cb.closure_cycle_id,
    cb.storage_point_id AS block_storage_point_id,
    cb.product_id AS block_product_id,

    CASE
        WHEN tr.request_type <> 'closure_salvage'
            THEN 'invalid_request_type'

        WHEN tr.storage_point_closure_id IS DISTINCT FROM
             cb.closure_cycle_id
            THEN 'closure_cycle_mismatch'

        WHEN trs.source_storage_point_id IS DISTINCT FROM
             cb.storage_point_id
            THEN 'source_storage_point_mismatch'

        WHEN tri.product_id IS DISTINCT FROM cb.product_id
            THEN 'source_product_mismatch'

        WHEN ci.id IS NULL
            THEN 'inspection_missing'

        WHEN cc.id IS NULL
            THEN 'closure_cycle_missing'

        WHEN cc.reopened_at IS NOT NULL
            THEN 'closure_cycle_reopened'

        ELSE 'unknown_closure_source_issue'
    END AS issue_type

FROM transfer_request_sources trs

JOIN transfer_requests tr
    ON tr.id = trs.transfer_request_id

JOIN transfer_request_items tri
    ON tri.id = trs.transfer_request_item_id
   AND tri.transfer_request_id = trs.transfer_request_id

LEFT JOIN storage_point_closure_blocks cb
    ON cb.id = trs.closure_block_id

LEFT JOIN storage_point_closure_inspections ci
    ON ci.id = trs.closure_inspection_id
   AND ci.closure_block_id = trs.closure_block_id

LEFT JOIN storage_point_closure_cycles cc
    ON cc.id = cb.closure_cycle_id

WHERE trs.is_active = TRUE
  AND tr.status NOT IN ('cancelled', 'rejected')
  AND (
      tr.request_type <> 'closure_salvage'
      OR cb.id IS NULL
      OR ci.id IS NULL
      OR cc.id IS NULL
      OR tr.storage_point_closure_id IS DISTINCT FROM
         cb.closure_cycle_id
      OR trs.source_storage_point_id IS DISTINCT FROM
         cb.storage_point_id
      OR tri.product_id IS DISTINCT FROM cb.product_id
      OR cc.reopened_at IS NOT NULL
  );


COMMIT;
