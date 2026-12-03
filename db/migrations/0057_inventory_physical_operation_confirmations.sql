-- =========================================================
-- 1. PRESERVE EXISTING INVENTORY OPERATION IMPLEMENTATIONS
-- =========================================================

ALTER FUNCTION block_inventory(
    UUID,
    INTEGER,
    TEXT,
    UUID,
    UUID,
    JSONB,
    TEXT
)
RENAME TO block_inventory_unchecked;

ALTER FUNCTION unblock_inventory(
    UUID,
    INTEGER,
    TEXT,
    UUID,
    UUID
)
RENAME TO unblock_inventory_unchecked;

ALTER FUNCTION adjust_inventory(
    UUID,
    INTEGER,
    TEXT,
    UUID,
    UUID,
    JSONB,
    TEXT
)
RENAME TO adjust_inventory_unchecked;


-- =========================================================
-- 2. BLOCK INVENTORY WITH STORAGE-POINT CONFIRMATION
-- =========================================================

CREATE OR REPLACE FUNCTION block_inventory(
    p_inventory_id UUID,
    p_quantity INTEGER,
    p_reason TEXT,
    p_user_id UUID,
    p_operation_key UUID,
    p_reservation_releases JSONB DEFAULT '[]'::JSONB,
    p_comment TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_storage_point_id UUID;
    v_existing_id UUID;
BEGIN
    IF p_operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    SELECT id
    INTO v_existing_id
    FROM inventory_blocks
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        RETURN block_inventory_unchecked(
            p_inventory_id,
            p_quantity,
            p_reason,
            p_user_id,
            p_operation_key,
            p_reservation_releases,
            p_comment
        );
    END IF;

    SELECT storage_point_id
    INTO v_storage_point_id
    FROM inventory
    WHERE id = p_inventory_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
    END IF;

    PERFORM assert_storage_point_physical_operation(
        v_storage_point_id,
        'inventory_block',
        p_operation_key
    );

    RETURN block_inventory_unchecked(
        p_inventory_id,
        p_quantity,
        p_reason,
        p_user_id,
        p_operation_key,
        p_reservation_releases,
        p_comment
    );
END;
$$;


-- =========================================================
-- 3. UNBLOCK INVENTORY WITH STORAGE-POINT CONFIRMATION
-- =========================================================

CREATE OR REPLACE FUNCTION unblock_inventory(
    p_block_id UUID,
    p_quantity INTEGER,
    p_reason TEXT,
    p_user_id UUID,
    p_operation_key UUID
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_storage_point_id UUID;
    v_existing_id UUID;
BEGIN
    IF p_operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    SELECT id
    INTO v_existing_id
    FROM inventory_block_movements
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        RETURN unblock_inventory_unchecked(
            p_block_id,
            p_quantity,
            p_reason,
            p_user_id,
            p_operation_key
        );
    END IF;

    SELECT i.storage_point_id
    INTO v_storage_point_id
    FROM inventory_blocks b
    JOIN inventory i
        ON i.id = b.inventory_id
    WHERE b.id = p_block_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_BLOCK_NOT_FOUND';
    END IF;

    PERFORM assert_storage_point_physical_operation(
        v_storage_point_id,
        'inventory_unblock',
        p_operation_key
    );

    RETURN unblock_inventory_unchecked(
        p_block_id,
        p_quantity,
        p_reason,
        p_user_id,
        p_operation_key
    );
END;
$$;


-- =========================================================
-- 4. ADJUST INVENTORY WITH STORAGE-POINT CONFIRMATION
-- =========================================================

CREATE OR REPLACE FUNCTION adjust_inventory(
    p_inventory_id UUID,
    p_actual_quantity INTEGER,
    p_reason TEXT,
    p_user_id UUID,
    p_operation_key UUID,
    p_reservation_releases JSONB DEFAULT '[]'::JSONB,
    p_accounting_act_number TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_storage_point_id UUID;
    v_existing_id UUID;
BEGIN
    IF p_operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    SELECT id
    INTO v_existing_id
    FROM inventory_movements
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        RETURN adjust_inventory_unchecked(
            p_inventory_id,
            p_actual_quantity,
            p_reason,
            p_user_id,
            p_operation_key,
            p_reservation_releases,
            p_accounting_act_number
        );
    END IF;

    SELECT storage_point_id
    INTO v_storage_point_id
    FROM inventory
    WHERE id = p_inventory_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
    END IF;

    PERFORM assert_storage_point_physical_operation(
        v_storage_point_id,
        'inventory_adjustment',
        p_operation_key
    );

    RETURN adjust_inventory_unchecked(
        p_inventory_id,
        p_actual_quantity,
        p_reason,
        p_user_id,
        p_operation_key,
        p_reservation_releases,
        p_accounting_act_number
    );
END;
$$;


-- =========================================================
-- 5. RESTRICT DIRECT EXECUTION OF INTERNAL IMPLEMENTATIONS
-- =========================================================

REVOKE ALL ON FUNCTION block_inventory_unchecked(
    UUID,
    INTEGER,
    TEXT,
    UUID,
    UUID,
    JSONB,
    TEXT
) FROM PUBLIC;

REVOKE ALL ON FUNCTION unblock_inventory_unchecked(
    UUID,
    INTEGER,
    TEXT,
    UUID,
    UUID
) FROM PUBLIC;

REVOKE ALL ON FUNCTION adjust_inventory_unchecked(
    UUID,
    INTEGER,
    TEXT,
    UUID,
    UUID,
    JSONB,
    TEXT
) FROM PUBLIC;


-- =========================================================
-- 6. VERIFY REQUIRED FUNCTIONS
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'assert_storage_point_physical_operation(uuid,text,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'PHYSICAL_OPERATION_GUARD_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'block_inventory_unchecked(uuid,integer,text,uuid,uuid,jsonb,text)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'INTERNAL_BLOCK_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'unblock_inventory_unchecked(uuid,integer,text,uuid,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'INTERNAL_UNBLOCK_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'adjust_inventory_unchecked(uuid,integer,text,uuid,uuid,jsonb,text)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'INTERNAL_ADJUSTMENT_FUNCTION_NOT_FOUND';
    END IF;
END;
$$;