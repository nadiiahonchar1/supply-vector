
BEGIN;

-- =========================================================
-- 1. REQUIRE OPERATION KEYS FOR NEW INVENTORY BLOCKS
-- =========================================================

CREATE OR REPLACE FUNCTION validate_inventory_block_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    IF NEW.initial_quantity IS NULL
       OR NEW.initial_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_INITIAL_BLOCK_QUANTITY';
    END IF;

    IF NEW.unblocked_quantity IS NULL
       OR NEW.unblocked_quantity <> 0 THEN
        RAISE EXCEPTION 'INVALID_INITIAL_UNBLOCKED_QUANTITY';
    END IF;

    IF NEW.reason IS NULL
       OR NEW.reason NOT IN (
           'damage',
           'suspected_damage',
           'loss',
           'other'
       ) THEN
        RAISE EXCEPTION 'INVALID_INVENTORY_BLOCK_REASON';
    END IF;

    IF NEW.reason = 'other'
       AND NULLIF(BTRIM(NEW.comment), '') IS NULL THEN
        RAISE EXCEPTION 'INVENTORY_BLOCK_COMMENT_REQUIRED';
    END IF;

    IF NEW.comment IS NOT NULL
       AND LENGTH(NEW.comment) > 2000 THEN
        RAISE EXCEPTION 'INVENTORY_BLOCK_COMMENT_TOO_LONG';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM users
        WHERE id = NEW.created_by
          AND is_active = TRUE
          AND deleted_at IS NULL
    ) THEN
        RAISE EXCEPTION 'ACTIVE_USER_REQUIRED';
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS inventory_blocks_insert_guard
ON inventory_blocks;

CREATE TRIGGER inventory_blocks_insert_guard
BEFORE INSERT
ON inventory_blocks
FOR EACH ROW
EXECUTE FUNCTION validate_inventory_block_insert();


-- =========================================================
-- 2. PROTECT INVENTORY BLOCK RECORDS
-- =========================================================

CREATE OR REPLACE FUNCTION validate_inventory_block_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'INVENTORY_BLOCK_CANNOT_BE_DELETED';
    END IF;

    IF NEW.inventory_id IS DISTINCT FROM OLD.inventory_id
       OR NEW.reason IS DISTINCT FROM OLD.reason
       OR NEW.initial_quantity IS DISTINCT FROM OLD.initial_quantity
       OR NEW.created_by IS DISTINCT FROM OLD.created_by
       OR NEW.created_at IS DISTINCT FROM OLD.created_at
       OR NEW.comment IS DISTINCT FROM OLD.comment
       OR NEW.operation_key IS DISTINCT FROM OLD.operation_key THEN
        RAISE EXCEPTION 'INVENTORY_BLOCK_METADATA_IS_IMMUTABLE';
    END IF;

    IF NEW.unblocked_quantity IS NULL
       OR NEW.unblocked_quantity < OLD.unblocked_quantity
       OR NEW.unblocked_quantity > NEW.initial_quantity THEN
        RAISE EXCEPTION 'INVALID_INVENTORY_BLOCK_RELEASE_QUANTITY';
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS inventory_blocks_mutation_guard
ON inventory_blocks;

CREATE TRIGGER inventory_blocks_mutation_guard
BEFORE UPDATE OR DELETE
ON inventory_blocks
FOR EACH ROW
EXECUTE FUNCTION validate_inventory_block_mutation();


-- =========================================================
-- 3. MAKE INVENTORY BLOCK MOVEMENT JOURNAL IMMUTABLE
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_inventory_block_movement_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'INVENTORY_BLOCK_MOVEMENT_IS_IMMUTABLE';
END;
$$;

DROP TRIGGER IF EXISTS inventory_block_movements_immutable
ON inventory_block_movements;

CREATE TRIGGER inventory_block_movements_immutable
BEFORE UPDATE OR DELETE
ON inventory_block_movements
FOR EACH ROW
EXECUTE FUNCTION prevent_inventory_block_movement_mutation();


-- =========================================================
-- 4. VALIDATE INVENTORY BLOCK MOVEMENT INSERTION
-- =========================================================

CREATE OR REPLACE FUNCTION validate_inventory_block_movement()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_block RECORD;
    v_existing_block_count BIGINT;
BEGIN
    IF NEW.block_id IS NULL THEN
        RAISE EXCEPTION 'INVENTORY_BLOCK_REQUIRED';
    END IF;

    IF NEW.quantity IS NULL OR NEW.quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_INVENTORY_BLOCK_MOVEMENT_QUANTITY';
    END IF;

    IF NEW.created_by IS NULL THEN
        RAISE EXCEPTION 'INVENTORY_BLOCK_MOVEMENT_ACTOR_REQUIRED';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM users
        WHERE id = NEW.created_by
          AND is_active = TRUE
          AND deleted_at IS NULL
    ) THEN
        RAISE EXCEPTION 'ACTIVE_USER_REQUIRED';
    END IF;

    IF NEW.operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    IF NEW.movement_type NOT IN ('block', 'unblock') THEN
        RAISE EXCEPTION 'INVALID_INVENTORY_BLOCK_MOVEMENT_TYPE';
    END IF;

    IF NEW.reason IS NULL OR BTRIM(NEW.reason) = '' THEN
        RAISE EXCEPTION 'INVENTORY_BLOCK_MOVEMENT_REASON_REQUIRED';
    END IF;

    IF NEW.reference_type IS DISTINCT FROM 'inventory_block' THEN
        RAISE EXCEPTION 'INVALID_INVENTORY_BLOCK_MOVEMENT_REFERENCE';
    END IF;

    SELECT
        b.id,
        b.inventory_id,
        b.reason,
        b.initial_quantity,
        b.unblocked_quantity,
        b.created_by,
        b.operation_key
    INTO v_block
    FROM inventory_blocks b
    WHERE b.id = NEW.block_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_BLOCK_NOT_FOUND';
    END IF;

    IF NEW.reference_id IS DISTINCT FROM v_block.id THEN
        RAISE EXCEPTION 'INVALID_INVENTORY_BLOCK_MOVEMENT_REFERENCE';
    END IF;

    IF NEW.movement_type = 'block' THEN

        SELECT COUNT(*)
        INTO v_existing_block_count
        FROM inventory_block_movements
        WHERE block_id = NEW.block_id
          AND movement_type = 'block';

        IF v_existing_block_count > 0 THEN
            RAISE EXCEPTION 'DUPLICATE_INVENTORY_BLOCK_MOVEMENT';
        END IF;

        IF NEW.quantity <> v_block.initial_quantity THEN
            RAISE EXCEPTION 'INVENTORY_BLOCK_MOVEMENT_QUANTITY_MISMATCH';
        END IF;

        IF NEW.reason IS DISTINCT FROM v_block.reason THEN
            RAISE EXCEPTION 'INVENTORY_BLOCK_MOVEMENT_REASON_MISMATCH';
        END IF;

        IF NEW.created_by IS DISTINCT FROM v_block.created_by THEN
            RAISE EXCEPTION 'INVENTORY_BLOCK_MOVEMENT_ACTOR_MISMATCH';
        END IF;

        IF NEW.operation_key IS DISTINCT FROM v_block.operation_key THEN
            RAISE EXCEPTION 'INVENTORY_BLOCK_MOVEMENT_KEY_MISMATCH';
        END IF;

    ELSE

        IF NEW.reason IS NULL OR BTRIM(NEW.reason) = '' THEN
            RAISE EXCEPTION 'UNBLOCK_REASON_REQUIRED';
        END IF;

    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS inventory_block_movement_guard
ON inventory_block_movements;

CREATE TRIGGER inventory_block_movement_guard
BEFORE INSERT
ON inventory_block_movements
FOR EACH ROW
EXECUTE FUNCTION validate_inventory_block_movement();


-- =========================================================
-- 5. DEFERRED JOURNAL CONSISTENCY VALIDATION
-- =========================================================

CREATE OR REPLACE FUNCTION validate_inventory_block_journal_consistency()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_block_id UUID;
    v_block RECORD;

    v_block_movement_count BIGINT;
    v_block_movement_quantity BIGINT;
    v_unblock_movement_quantity BIGINT;
BEGIN
    IF TG_TABLE_NAME = 'inventory_blocks' THEN
        v_block_id := NEW.id;
    ELSE
        v_block_id := NEW.block_id;
    END IF;

    SELECT *
    INTO v_block
    FROM inventory_blocks
    WHERE id = v_block_id;

    IF NOT FOUND THEN
        RETURN NULL;
    END IF;

    SELECT
        COUNT(*) FILTER (
            WHERE movement_type = 'block'
        ),
        COALESCE(
            SUM(quantity) FILTER (
                WHERE movement_type = 'block'
            ),
            0
        ),
        COALESCE(
            SUM(quantity) FILTER (
                WHERE movement_type = 'unblock'
            ),
            0
        )
    INTO
        v_block_movement_count,
        v_block_movement_quantity,
        v_unblock_movement_quantity
    FROM inventory_block_movements
    WHERE block_id = v_block.id;

    IF v_block.operation_key IS NOT NULL THEN

        IF v_block_movement_count <> 1 THEN
            RAISE EXCEPTION
                'INVENTORY_BLOCK_PRIMARY_MOVEMENT_MISSING_OR_DUPLICATED';
        END IF;

        IF v_block_movement_quantity <> v_block.initial_quantity THEN
            RAISE EXCEPTION
                'INVENTORY_BLOCK_JOURNAL_INITIAL_QUANTITY_MISMATCH';
        END IF;

        IF v_unblock_movement_quantity <> v_block.unblocked_quantity THEN
            RAISE EXCEPTION
                'INVENTORY_BLOCK_JOURNAL_UNBLOCK_QUANTITY_MISMATCH';
        END IF;

    ELSE

        -- Legacy records are allowed to have no initial journal
        -- entry, but their journal cannot exceed their balance.
        IF v_unblock_movement_quantity > v_block.unblocked_quantity THEN
            RAISE EXCEPTION
                'LEGACY_INVENTORY_BLOCK_JOURNAL_EXCEEDS_BALANCE';
        END IF;

    END IF;

    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS inventory_block_journal_deferred_guard
ON inventory_blocks;

CREATE CONSTRAINT TRIGGER inventory_block_journal_deferred_guard
AFTER INSERT OR UPDATE
ON inventory_blocks
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW
EXECUTE FUNCTION validate_inventory_block_journal_consistency();


DROP TRIGGER IF EXISTS inventory_block_movement_deferred_guard
ON inventory_block_movements;

CREATE CONSTRAINT TRIGGER inventory_block_movement_deferred_guard
AFTER INSERT
ON inventory_block_movements
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW
EXECUTE FUNCTION validate_inventory_block_journal_consistency();


-- =========================================================
-- 6. INDEPENDENT INVENTORY BLOCK STATUS
-- =========================================================

CREATE OR REPLACE VIEW v_inventory_independent_block_status AS
SELECT
    b.id AS inventory_block_id,
    b.inventory_id,

    b.initial_quantity,
    b.unblocked_quantity,

    (
        b.initial_quantity - b.unblocked_quantity
    ) AS remaining_blocked_quantity,

    b.reason,
    b.comment,
    b.created_by,
    b.created_at

FROM inventory_blocks b

WHERE b.initial_quantity > b.unblocked_quantity;


-- =========================================================
-- 7. INVENTORY BLOCK JOURNAL INTEGRITY
-- =========================================================

CREATE OR REPLACE VIEW v_inventory_block_journal_integrity AS
SELECT
    b.id AS inventory_block_id,
    b.inventory_id,

    b.operation_key,
    b.initial_quantity,
    b.unblocked_quantity,

    COALESCE(
        SUM(m.quantity) FILTER (
            WHERE m.movement_type = 'block'
        ),
        0
    ) AS journal_blocked_quantity,

    COALESCE(
        SUM(m.quantity) FILTER (
            WHERE m.movement_type = 'unblock'
        ),
        0
    ) AS journal_unblocked_quantity,

    COUNT(*) FILTER (
        WHERE m.movement_type = 'block'
    ) AS block_movement_count,

    COUNT(*) FILTER (
        WHERE m.movement_type = 'unblock'
    ) AS unblock_movement_count,

    CASE
        WHEN b.operation_key IS NOT NULL
         AND COUNT(*) FILTER (
             WHERE m.movement_type = 'block'
         ) <> 1
            THEN FALSE

        WHEN b.operation_key IS NOT NULL
         AND COALESCE(
             SUM(m.quantity) FILTER (
                 WHERE m.movement_type = 'block'
             ),
             0
         ) <> b.initial_quantity
            THEN FALSE

        WHEN COALESCE(
             SUM(m.quantity) FILTER (
                 WHERE m.movement_type = 'unblock'
             ),
             0
         ) <> b.unblocked_quantity
            THEN FALSE

        ELSE TRUE
    END AS is_valid

FROM inventory_blocks b

LEFT JOIN inventory_block_movements m
    ON m.block_id = b.id

GROUP BY
    b.id,
    b.inventory_id,
    b.operation_key,
    b.initial_quantity,
    b.unblocked_quantity;


-- =========================================================
-- 8. INVENTORY BLOCK INTEGRITY ISSUES
-- =========================================================

CREATE OR REPLACE VIEW v_inventory_block_integrity_issues AS
SELECT
    j.*,

    CASE
        WHEN j.block_movement_count = 0
            THEN 'initial_block_movement_missing'

        WHEN j.block_movement_count > 1
            THEN 'duplicate_initial_block_movement'

        WHEN j.journal_blocked_quantity <> j.initial_quantity
            THEN 'initial_block_quantity_mismatch'

        WHEN j.journal_unblocked_quantity <> j.unblocked_quantity
            THEN 'unblock_quantity_mismatch'

        ELSE 'unknown_integrity_issue'
    END AS issue_type

FROM v_inventory_block_journal_integrity j

WHERE j.is_valid = FALSE;


COMMIT;
