-- =========================================================
-- 1. VALIDATE CLOSURE SALVAGE SOURCES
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

  v_inspection_allocated_quantity BIGINT;
  v_inspection_released_quantity BIGINT;
  v_block_allocated_quantity BIGINT;

  v_remaining_block_quantity BIGINT;
BEGIN
  SELECT
    tr.id,
    tr.request_type,
    tr.storage_point_closure_id,
    tr.destination_storage_point_id,
    tr.status
  INTO v_request
  FROM transfer_request_items tri
  JOIN transfer_requests tr
    ON tr.id = tri.transfer_request_id
  WHERE tri.id = NEW.transfer_request_item_id
  FOR UPDATE OF tr;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
  END IF;

  SELECT
    tri.id,
    tri.product_id,
    tri.requested_quantity,
    tri.cancelled_quantity
  INTO v_request_item
  FROM transfer_request_items tri
  WHERE tri.id = NEW.transfer_request_item_id;

  IF v_request.status <> 'draft' THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'TRANSFER_REQUEST_NOT_EDITABLE';
  END IF;

  IF NEW.closure_block_id IS NULL THEN
    IF v_request.request_type <> 'standard'
       OR NEW.closure_inspection_id IS NOT NULL THEN
      RAISE EXCEPTION USING
        ERRCODE = 'P0001',
        MESSAGE = 'CLOSURE_SALVAGE_SOURCE_REQUIRED';
    END IF;

    RETURN NEW;
  END IF;

  IF v_request.request_type <> 'closure_salvage'
     OR v_request.storage_point_closure_id IS NULL
     OR NEW.closure_inspection_id IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'INVALID_CLOSURE_SALVAGE_REQUEST';
  END IF;

  IF NEW.allocated_quantity IS NULL
     OR NEW.allocated_quantity <= 0 THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'INVALID_SOURCE_ALLOCATION';
  END IF;

  SELECT
    cb.id,
    cb.closure_id,
    cb.storage_point_id,
    cb.product_id,
    cb.closure_cycle_id,
    cb.initial_quantity,
    cb.released_quantity
  INTO v_closure_block
  FROM storage_point_closure_blocks cb
  WHERE cb.id = NEW.closure_block_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'CLOSURE_BLOCK_NOT_FOUND';
  END IF;

  IF v_closure_block.closure_id
       IS DISTINCT FROM v_request.storage_point_closure_id
     OR v_closure_block.storage_point_id
       IS DISTINCT FROM NEW.source_storage_point_id
     OR v_closure_block.product_id
       IS DISTINCT FROM v_request_item.product_id THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'CLOSURE_SOURCE_MISMATCH';
  END IF;

  IF NEW.source_storage_point_id
       = v_request.destination_storage_point_id THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'SOURCE_EQUALS_DESTINATION';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM storage_points sp
    WHERE sp.id = NEW.source_storage_point_id
      AND sp.status = 'closed'
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'CLOSURE_SOURCE_NOT_CLOSED';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM storage_points sp
    WHERE sp.id = v_request.destination_storage_point_id
      AND sp.status <> 'closed'
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'DESTINATION_NOT_AVAILABLE';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM storage_point_closure_cycles c
    WHERE c.id = v_closure_block.closure_cycle_id
      AND c.storage_point_id = v_closure_block.storage_point_id
      AND c.reopened_at IS NULL
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'CLOSURE_CYCLE_NOT_ACTIVE';
  END IF;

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
    AND ci.closure_cycle_id = v_closure_block.closure_cycle_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'CLOSURE_INSPECTION_NOT_FOUND';
  END IF;

  IF v_inspection.inspected_quantity IS NULL
     OR v_inspection.inspected_quantity <= 0
     OR v_inspection.suitable_quantity IS NULL
     OR v_inspection.suitable_quantity < 0
     OR v_inspection.suitable_quantity
        > v_inspection.inspected_quantity THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'INVALID_INSPECTION_SUITABLE_QUANTITY';
  END IF;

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
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'INSUFFICIENT_INSPECTED_SALVAGE_QUANTITY';
  END IF;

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
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'INVALID_CLOSURE_BLOCK_BALANCE';
  END IF;

  IF v_block_allocated_quantity
     + NEW.allocated_quantity
     > v_remaining_block_quantity THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'SALVAGE_QUANTITY_EXCEEDS_REMAINING_BLOCK';
  END IF;

  RETURN NEW;
END;
$$;


-- =========================================================
-- 2. VALIDATE SOURCE STORAGE POINT
-- =========================================================

CREATE OR REPLACE FUNCTION validate_transfer_request_source_point()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
  v_request RECORD;
  v_point RECORD;
BEGIN
  SELECT
    tr.id,
    tr.status,
    tr.destination_storage_point_id,
    tr.request_type
  INTO v_request
  FROM transfer_request_items tri
  JOIN transfer_requests tr
    ON tr.id = tri.transfer_request_id
  WHERE tri.id = NEW.transfer_request_item_id
  FOR UPDATE OF tri, tr;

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

  IF NEW.source_storage_point_id
     = v_request.destination_storage_point_id THEN
    RAISE EXCEPTION 'SOURCE_EQUALS_DESTINATION';
  END IF;

  SELECT
    id,
    status
  INTO v_point
  FROM storage_points
  WHERE id = NEW.source_storage_point_id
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

  RETURN NEW;
END;
$$;


-- =========================================================
-- 3. ENSURE CLOSURE SOURCE VALIDATION TRIGGER IS PRESENT
-- =========================================================

DROP TRIGGER IF EXISTS transfer_request_closure_source_validation
ON transfer_request_sources;

CREATE TRIGGER transfer_request_closure_source_validation
BEFORE INSERT OR UPDATE OF
  transfer_request_item_id,
  source_storage_point_id,
  allocated_quantity,
  closure_block_id,
  closure_inspection_id
ON transfer_request_sources
FOR EACH ROW
EXECUTE FUNCTION validate_transfer_request_closure_source();


-- =========================================================
-- 4. PREVENT REQUEST TYPE CHANGES AFTER SOURCE CREATION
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
      RAISE EXCEPTION USING
        ERRCODE = 'P0001',
        MESSAGE = 'TRANSFER_REQUEST_TYPE_IMMUTABLE';
    END IF;

    IF EXISTS (
      SELECT 1
      FROM transfer_request_sources trs
      JOIN transfer_request_items tri
        ON tri.id = trs.transfer_request_item_id
      WHERE tri.transfer_request_id = OLD.id
    ) THEN
      RAISE EXCEPTION USING
        ERRCODE = 'P0001',
        MESSAGE = 'TRANSFER_REQUEST_SOURCES_ALREADY_DEFINED';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;


-- =========================================================
-- 5. ATTACH SOURCE AND REQUEST VALIDATION TRIGGERS
-- =========================================================

DROP TRIGGER IF EXISTS transfer_request_source_point_validation
ON transfer_request_sources;

CREATE TRIGGER transfer_request_source_point_validation
BEFORE INSERT OR UPDATE OF
  transfer_request_item_id,
  source_storage_point_id,
  closure_block_id,
  closure_inspection_id
ON transfer_request_sources
FOR EACH ROW
EXECUTE FUNCTION validate_transfer_request_source_point();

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
        - COALESCE(inspection_allocations.inspection_allocated_quantity, 0)
        - COALESCE(releases.inspection_released_quantity, 0),

      cb.initial_quantity::BIGINT
        - cb.released_quantity::BIGINT
        - COALESCE(allocations.block_allocated_quantity, 0)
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
  JOIN transfer_request_items tri
    ON tri.id = trs.transfer_request_item_id
  JOIN transfer_requests tr
    ON tr.id = tri.transfer_request_id
  WHERE trs.closure_block_id = cb.id
    AND trs.is_active = TRUE
    AND tr.status NOT IN ('cancelled', 'rejected')
) allocations ON TRUE

LEFT JOIN LATERAL (
  SELECT
    COALESCE(SUM(trs.allocated_quantity), 0)::BIGINT
      AS inspection_allocated_quantity
  FROM transfer_request_sources trs
  JOIN transfer_request_items tri
    ON tri.id = trs.transfer_request_item_id
  JOIN transfer_requests tr
    ON tr.id = tri.transfer_request_id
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