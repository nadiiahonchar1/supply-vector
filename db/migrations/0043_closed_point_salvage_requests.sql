-- =========================================================
-- 1. PERMISSIONS
-- =========================================================

INSERT INTO permissions (code, name)
VALUES
  ('salvage_request_create', 'Create salvage requests'),
  ('salvage_request_approve', 'Approve salvage requests'),
  ('salvage_request_view', 'View salvage requests')
ON CONFLICT (code) DO NOTHING;


-- =========================================================
-- 2. SALVAGE REQUESTS
-- =========================================================

CREATE TABLE salvage_requests (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

  request_number BIGINT GENERATED ALWAYS AS IDENTITY UNIQUE,

  source_storage_point_id UUID NOT NULL
    REFERENCES storage_points(id) ON DELETE RESTRICT,

  destination_storage_point_id UUID NOT NULL
    REFERENCES storage_points(id) ON DELETE RESTRICT,

  status TEXT NOT NULL DEFAULT 'pending',

  reason TEXT NOT NULL,

  created_by UUID NOT NULL
    REFERENCES users(id) ON DELETE RESTRICT,

  approved_by UUID
    REFERENCES users(id) ON DELETE RESTRICT,

  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  approved_at TIMESTAMPTZ,

  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  CONSTRAINT salvage_request_points_check
    CHECK (
      source_storage_point_id <> destination_storage_point_id
    ),

  CONSTRAINT salvage_request_status_check
    CHECK (
      status IN (
        'pending',
        'approved',
        'rejected',
        'in_progress',
        'fulfilled',
        'cancelled'
      )
    ),

  CONSTRAINT salvage_request_reason_check
    CHECK (
      LENGTH(BTRIM(reason)) BETWEEN 1 AND 2000
    ),

  CONSTRAINT salvage_request_approval_check
    CHECK (
      (
        status IN ('approved', 'in_progress', 'fulfilled')
        AND approved_by IS NOT NULL
        AND approved_at IS NOT NULL
      )
      OR
      (
        status IN ('pending', 'rejected', 'cancelled')
        AND approved_by IS NULL
        AND approved_at IS NULL
      )
    )
);


CREATE INDEX salvage_requests_source_idx
  ON salvage_requests(source_storage_point_id, created_at DESC);

CREATE INDEX salvage_requests_destination_idx
  ON salvage_requests(destination_storage_point_id, created_at DESC);

CREATE INDEX salvage_requests_status_idx
  ON salvage_requests(status, created_at DESC);


-- =========================================================
-- 3. SALVAGE REQUEST ITEMS
-- =========================================================

CREATE TABLE salvage_request_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

  salvage_request_id UUID NOT NULL
    REFERENCES salvage_requests(id) ON DELETE RESTRICT,

  closure_block_id UUID NOT NULL
    REFERENCES storage_point_closure_blocks(id) ON DELETE RESTRICT,

  inspection_id UUID NOT NULL
    REFERENCES storage_point_closure_inspections(id) ON DELETE RESTRICT,

  product_id UUID NOT NULL
    REFERENCES products(id) ON DELETE RESTRICT,

  requested_quantity INTEGER NOT NULL,

  approved_quantity INTEGER,

  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  CONSTRAINT salvage_request_item_quantity_check
    CHECK (requested_quantity > 0),

  CONSTRAINT salvage_request_item_approved_quantity_check
    CHECK (
      approved_quantity IS NULL
      OR (
        approved_quantity > 0
        AND approved_quantity <= requested_quantity
      )
    ),

  CONSTRAINT salvage_request_item_unique_inspection
    UNIQUE (salvage_request_id, inspection_id)
);


CREATE INDEX salvage_request_items_request_idx
  ON salvage_request_items(salvage_request_id);

CREATE INDEX salvage_request_items_block_idx
  ON salvage_request_items(closure_block_id);

CREATE INDEX salvage_request_items_inspection_idx
  ON salvage_request_items(inspection_id);


-- =========================================================
-- 4. STATUS HISTORY
-- =========================================================

CREATE TABLE salvage_request_status_history (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

  salvage_request_id UUID NOT NULL
    REFERENCES salvage_requests(id) ON DELETE RESTRICT,

  old_status TEXT,

  new_status TEXT NOT NULL,

  changed_by UUID NOT NULL
    REFERENCES users(id) ON DELETE RESTRICT,

  reason TEXT,

  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  CONSTRAINT salvage_request_history_status_check
    CHECK (
      new_status IN (
        'pending',
        'approved',
        'rejected',
        'in_progress',
        'fulfilled',
        'cancelled'
      )
    ),

  CONSTRAINT salvage_request_history_reason_check
    CHECK (
      reason IS NULL OR LENGTH(reason) <= 2000
    )
);


CREATE INDEX salvage_request_status_history_idx
  ON salvage_request_status_history(
    salvage_request_id,
    created_at DESC
  );


-- =========================================================
-- 5. RECORD REQUEST CREATION AND STATUS CHANGES
-- =========================================================

CREATE OR REPLACE FUNCTION record_salvage_request_status()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
  v_actor UUID;
BEGIN
  IF TG_OP = 'INSERT' THEN
    v_actor := NEW.created_by;

    INSERT INTO salvage_request_status_history (
      salvage_request_id,
      old_status,
      new_status,
      changed_by
    )
    VALUES (
      NEW.id,
      NULL,
      NEW.status,
      v_actor
    );

    RETURN NEW;
  END IF;

  IF OLD.status IS DISTINCT FROM NEW.status THEN
    v_actor := COALESCE(NEW.approved_by, NEW.created_by);

    INSERT INTO salvage_request_status_history (
      salvage_request_id,
      old_status,
      new_status,
      changed_by
    )
    VALUES (
      NEW.id,
      OLD.status,
      NEW.status,
      v_actor
    );
  END IF;

  RETURN NEW;
END;
$$;


CREATE TRIGGER salvage_request_status_history_trigger
AFTER INSERT OR UPDATE OF status
ON salvage_requests
FOR EACH ROW
EXECUTE FUNCTION record_salvage_request_status();


-- =========================================================
-- 6. VALIDATE SALVAGE REQUEST ITEMS
-- =========================================================

CREATE OR REPLACE FUNCTION validate_salvage_request_item()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
  v_request RECORD;
  v_block RECORD;
  v_inspection RECORD;
  v_allocated_quantity BIGINT;
  v_released_quantity BIGINT;
  v_remaining_block_quantity BIGINT;
BEGIN
  SELECT
    r.id,
    r.source_storage_point_id,
    r.destination_storage_point_id,
    r.status
  INTO v_request
  FROM salvage_requests r
  WHERE r.id = NEW.salvage_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'SALVAGE_REQUEST_NOT_FOUND';
  END IF;

  IF v_request.status <> 'pending' THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'SALVAGE_REQUEST_NOT_EDITABLE';
  END IF;

  IF NEW.requested_quantity IS NULL
     OR NEW.requested_quantity <= 0 THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'INVALID_SALVAGE_REQUEST_QUANTITY';
  END IF;

  IF NEW.approved_quantity IS NOT NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'APPROVED_QUANTITY_NOT_ALLOWED_WHILE_PENDING';
  END IF;

  SELECT
    b.id,
    b.storage_point_id,
    b.product_id,
    b.closure_cycle_id,
    b.initial_quantity,
    b.released_quantity
  INTO v_block
  FROM storage_point_closure_blocks b
  WHERE b.id = NEW.closure_block_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'CLOSURE_BLOCK_NOT_FOUND';
  END IF;

  IF v_block.storage_point_id
       <> v_request.source_storage_point_id
     OR v_block.product_id <> NEW.product_id THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'SALVAGE_SOURCE_MISMATCH';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM storage_points sp
    WHERE sp.id = v_request.source_storage_point_id
      AND sp.status = 'closed'
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'SALVAGE_SOURCE_NOT_CLOSED';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM storage_points sp
    WHERE sp.id = v_request.destination_storage_point_id
      AND sp.status IN ('active', 'unavailable')
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'SALVAGE_DESTINATION_NOT_AVAILABLE';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM storage_point_closure_cycles c
    WHERE c.id = v_block.closure_cycle_id
      AND c.storage_point_id = v_block.storage_point_id
      AND c.reopened_at IS NULL
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'SALVAGE_CLOSURE_CYCLE_NOT_ACTIVE';
  END IF;

  SELECT
    i.id,
    i.closure_block_id,
    i.closure_cycle_id,
    i.inspected_quantity,
    i.suitable_quantity
  INTO v_inspection
  FROM storage_point_closure_inspections i
  WHERE i.id = NEW.inspection_id
    AND i.closure_block_id = NEW.closure_block_id
    AND i.closure_cycle_id = v_block.closure_cycle_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'SALVAGE_INSPECTION_NOT_FOUND';
  END IF;

  IF v_inspection.suitable_quantity IS NULL
     OR v_inspection.suitable_quantity <= 0
     OR v_inspection.suitable_quantity
        > v_inspection.inspected_quantity THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'INVALID_INSPECTION_SUITABLE_QUANTITY';
  END IF;

  v_remaining_block_quantity :=
    v_block.initial_quantity - v_block.released_quantity;

  IF v_remaining_block_quantity <= 0 THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'CLOSURE_BLOCK_ALREADY_RELEASED';
  END IF;

  SELECT COALESCE(SUM(sri.requested_quantity), 0)
  INTO v_allocated_quantity
  FROM salvage_request_items sri
  JOIN salvage_requests r
    ON r.id = sri.salvage_request_id
  WHERE sri.inspection_id = NEW.inspection_id
    AND sri.id IS DISTINCT FROM NEW.id
    AND r.status IN (
      'pending',
      'approved',
      'in_progress'
    );

  SELECT COALESCE(SUM(m.quantity), 0)
  INTO v_released_quantity
  FROM storage_point_closure_block_movements m
  WHERE m.inspection_id = NEW.inspection_id
    AND m.movement_type = 'release';

  IF v_allocated_quantity
     + v_released_quantity
     + NEW.requested_quantity
     > v_inspection.suitable_quantity THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'INSUFFICIENT_INSPECTED_SALVAGE_QUANTITY';
  END IF;

  IF v_allocated_quantity
     + v_released_quantity
     + NEW.requested_quantity
     > v_remaining_block_quantity THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'SALVAGE_QUANTITY_EXCEEDS_REMAINING_BLOCK';
  END IF;

  RETURN NEW;
END;
$$;


CREATE TRIGGER salvage_request_item_validation_trigger
BEFORE INSERT OR UPDATE OF
  salvage_request_id,
  closure_block_id,
  inspection_id,
  product_id,
  requested_quantity,
  approved_quantity
ON salvage_request_items
FOR EACH ROW
EXECUTE FUNCTION validate_salvage_request_item();


-- =========================================================
-- 7. PROTECT ITEMS AFTER REQUEST SUBMISSION
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_salvage_item_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
  v_request_id UUID;
  v_status TEXT;
BEGIN
  IF TG_OP = 'DELETE' THEN
    v_request_id := OLD.salvage_request_id;
  ELSE
    v_request_id := NEW.salvage_request_id;
  END IF;

  SELECT r.status
  INTO v_status
  FROM salvage_requests r
  WHERE r.id = v_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'SALVAGE_REQUEST_NOT_FOUND';
  END IF;

  IF v_status <> 'pending' THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'SALVAGE_REQUEST_ITEMS_IMMUTABLE';
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;

  RETURN NEW;
END;
$$;


CREATE TRIGGER salvage_request_item_mutation_guard
BEFORE UPDATE OR DELETE
ON salvage_request_items
FOR EACH ROW
EXECUTE FUNCTION prevent_salvage_item_mutation();


-- =========================================================
-- 8. PROTECT REQUEST DELETION
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_salvage_request_deletion()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE EXCEPTION USING
    ERRCODE = 'P0001',
    MESSAGE = 'SALVAGE_REQUEST_DELETION_NOT_ALLOWED';
END;
$$;


CREATE TRIGGER salvage_request_deletion_guard
BEFORE DELETE
ON salvage_requests
FOR EACH ROW
EXECUTE FUNCTION prevent_salvage_request_deletion();


-- =========================================================
-- 9. AVAILABLE SALVAGE QUANTITY BY INSPECTION
-- =========================================================

CREATE OR REPLACE VIEW v_salvage_available_quantity AS
SELECT
  b.id AS closure_block_id,
  b.closure_cycle_id,
  b.storage_point_id,
  b.product_id,

  i.id AS inspection_id,

  i.inspected_quantity,
  i.suitable_quantity,

  b.initial_quantity - b.released_quantity
    AS remaining_closure_block_quantity,

  COALESCE(allocations.requested_quantity, 0)
    AS allocated_request_quantity,

  COALESCE(releases.released_quantity, 0)
    AS released_inspection_quantity,

  GREATEST(
    LEAST(
      i.suitable_quantity,
      b.initial_quantity - b.released_quantity
    )
    - COALESCE(allocations.requested_quantity, 0)
    - COALESCE(releases.released_quantity, 0),
    0
  ) AS available_for_salvage

FROM storage_point_closure_blocks b

JOIN storage_point_closure_inspections i
  ON i.closure_block_id = b.id
 AND i.closure_cycle_id = b.closure_cycle_id

LEFT JOIN LATERAL (
  SELECT
    SUM(sri.requested_quantity) AS requested_quantity
  FROM salvage_request_items sri
  JOIN salvage_requests r
    ON r.id = sri.salvage_request_id
  WHERE sri.inspection_id = i.id
    AND r.status IN (
      'pending',
      'approved',
      'in_progress'
    )
) allocations ON TRUE

LEFT JOIN LATERAL (
  SELECT
    SUM(m.quantity) AS released_quantity
  FROM storage_point_closure_block_movements m
  WHERE m.inspection_id = i.id
    AND m.movement_type = 'release'
) releases ON TRUE;