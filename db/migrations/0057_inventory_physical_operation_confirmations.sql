
BEGIN;

-- =========================================================
-- 1. PRESERVE EXISTING INVENTORY OPERATION IMPLEMENTATIONS
-- =========================================================

ALTER FUNCTION public.block_inventory(
    UUID,
    INTEGER,
    TEXT,
    UUID,
    UUID,
    JSONB,
    TEXT
)
RENAME TO block_inventory_unchecked;

ALTER FUNCTION public.unblock_inventory(
    UUID,
    INTEGER,
    TEXT,
    UUID,
    UUID
)
RENAME TO unblock_inventory_unchecked;

ALTER FUNCTION public.adjust_inventory(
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
-- 2. BLOCK INVENTORY
-- =========================================================

CREATE FUNCTION public.block_inventory(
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
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
    v_storage_point_id UUID;
    v_existing RECORD;
BEGIN
    IF p_inventory_id IS NULL
       OR p_quantity IS NULL
       OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;

    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'ACTOR_REQUIRED';
    END IF;

    IF p_operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    IF p_reservation_releases IS NULL
       OR jsonb_typeof(p_reservation_releases) <> 'array' THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_RELEASE_LIST';
    END IF;

    IF p_reason IS NULL
       OR p_reason NOT IN (
           'damage',
           'suspected_damage',
           'loss',
           'other'
       ) THEN
        RAISE EXCEPTION 'INVALID_INVENTORY_BLOCK_REASON';
    END IF;

    IF p_reason = 'other'
       AND NULLIF(BTRIM(p_comment), '') IS NULL THEN
        RAISE EXCEPTION 'INVENTORY_BLOCK_COMMENT_REQUIRED';
    END IF;

    IF p_comment IS NOT NULL
       AND LENGTH(p_comment) > 2000 THEN
        RAISE EXCEPTION 'INVENTORY_BLOCK_COMMENT_TOO_LONG';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    -- An identical retry returns the original block.
    -- It must never execute the block operation again.
    SELECT *
    INTO v_existing
    FROM public.inventory_blocks
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.inventory_id
                IS DISTINCT FROM p_inventory_id
           OR v_existing.initial_quantity
                IS DISTINCT FROM p_quantity
           OR v_existing.reason
                IS DISTINCT FROM p_reason
           OR v_existing.created_by
                IS DISTINCT FROM p_user_id
           OR v_existing.comment
                IS DISTINCT FROM p_comment THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.id;
    END IF;

    -- Lock request context before the storage point.
    PERFORM public.lock_inventory_reservation_context(
        p_inventory_id,
        p_reservation_releases
    );

    SELECT i.storage_point_id
    INTO v_storage_point_id
    FROM public.inventory i
    WHERE i.id = p_inventory_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
    END IF;

    -- Locks the storage point and validates the required
    -- confirmation when the point is unavailable.
    PERFORM public.assert_storage_point_physical_operation(
        v_storage_point_id,
        'inventory_block',
        p_operation_key
    );

    RETURN public.block_inventory_unchecked(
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
-- 3. UNBLOCK INVENTORY
-- =========================================================

CREATE FUNCTION public.unblock_inventory(
    p_block_id UUID,
    p_quantity INTEGER,
    p_reason TEXT,
    p_user_id UUID,
    p_operation_key UUID
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
    v_inventory_id UUID;
    v_storage_point_id UUID;
    v_existing RECORD;
BEGIN
    IF p_block_id IS NULL
       OR p_quantity IS NULL
       OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;

    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'ACTOR_REQUIRED';
    END IF;

    IF p_reason IS NULL
       OR BTRIM(p_reason) = '' THEN
        RAISE EXCEPTION 'UNBLOCK_REASON_REQUIRED';
    END IF;

    IF p_operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    -- Return the original journal entry on an identical retry.
    SELECT *
    INTO v_existing
    FROM public.inventory_block_movements
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.block_id
                IS DISTINCT FROM p_block_id
           OR v_existing.movement_type
                IS DISTINCT FROM 'unblock'
           OR v_existing.quantity
                IS DISTINCT FROM p_quantity
           OR v_existing.reason
                IS DISTINCT FROM p_reason
           OR v_existing.created_by
                IS DISTINCT FROM p_user_id
           OR v_existing.reference_type
                IS DISTINCT FROM 'inventory_block'
           OR v_existing.reference_id
                IS DISTINCT FROM p_block_id THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.id;
    END IF;

    -- Resolve the inventory and point without locking child rows.
    SELECT
        i.id,
        i.storage_point_id
    INTO
        v_inventory_id,
        v_storage_point_id
    FROM public.inventory_blocks b
    JOIN public.inventory i
        ON i.id = b.inventory_id
    WHERE b.id = p_block_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_BLOCK_NOT_FOUND';
    END IF;

    -- The assertion locks the point before the internal
    -- implementation locks inventory and the block.
    PERFORM public.assert_storage_point_physical_operation(
        v_storage_point_id,
        'inventory_unblock',
        p_operation_key
    );

    RETURN public.unblock_inventory_unchecked(
        p_block_id,
        p_quantity,
        p_reason,
        p_user_id,
        p_operation_key
    );
END;
$$;


-- =========================================================
-- 4. ADJUST INVENTORY
-- =========================================================

CREATE FUNCTION public.adjust_inventory(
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
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
    v_storage_point_id UUID;
    v_existing RECORD;
BEGIN
    IF p_inventory_id IS NULL
       OR p_actual_quantity IS NULL
       OR p_actual_quantity < 0 THEN
        RAISE EXCEPTION 'INVALID_ACTUAL_INVENTORY_QUANTITY';
    END IF;

    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'ACTOR_REQUIRED';
    END IF;

    IF p_operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    IF p_reason IS NULL
       OR BTRIM(p_reason) = '' THEN
        RAISE EXCEPTION 'INVENTORY_ADJUSTMENT_REASON_REQUIRED';
    END IF;

    IF p_reservation_releases IS NULL
       OR jsonb_typeof(p_reservation_releases) <> 'array' THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_RELEASE_LIST';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    -- An identical retry returns the original adjustment movement.
    -- A key belonging to another movement type cannot be reused.
    SELECT *
    INTO v_existing
    FROM public.inventory_movements
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.inventory_id
                IS DISTINCT FROM p_inventory_id
           OR v_existing.movement_type
                IS DISTINCT FROM 'adjustment'
           OR v_existing.quantity_after
                IS DISTINCT FROM p_actual_quantity
           OR v_existing.reason
                IS DISTINCT FROM p_reason
           OR v_existing.accounting_act_number
                IS DISTINCT FROM p_accounting_act_number
           OR v_existing.created_by
                IS DISTINCT FROM p_user_id
           OR v_existing.reference_type
                IS DISTINCT FROM 'inventory_adjustment'
           OR v_existing.reference_id
                IS DISTINCT FROM p_inventory_id THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.id;
    END IF;

    -- Lock request context before the storage point whenever
    -- the adjustment may release reservations.
    PERFORM public.lock_inventory_reservation_context(
        p_inventory_id,
        p_reservation_releases
    );

    SELECT i.storage_point_id
    INTO v_storage_point_id
    FROM public.inventory i
    WHERE i.id = p_inventory_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
    END IF;

    PERFORM public.assert_storage_point_physical_operation(
        v_storage_point_id,
        'inventory_adjustment',
        p_operation_key
    );

    RETURN public.adjust_inventory_unchecked(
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

REVOKE ALL ON FUNCTION public.block_inventory_unchecked(
    UUID,
    INTEGER,
    TEXT,
    UUID,
    UUID,
    JSONB,
    TEXT
) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.unblock_inventory_unchecked(
    UUID,
    INTEGER,
    TEXT,
    UUID,
    UUID
) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.adjust_inventory_unchecked(
    UUID,
    INTEGER,
    TEXT,
    UUID,
    UUID,
    JSONB,
    TEXT
) FROM PUBLIC;


-- =========================================================
-- 6. VERIFY REQUIRED FUNCTIONS AND TABLE STRUCTURE
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.assert_storage_point_physical_operation(uuid,text,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'PHYSICAL_OPERATION_GUARD_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.lock_inventory_reservation_context(uuid,jsonb)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'INVENTORY_RESERVATION_CONTEXT_LOCK_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.block_inventory_unchecked(uuid,integer,text,uuid,uuid,jsonb,text)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'INTERNAL_BLOCK_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.unblock_inventory_unchecked(uuid,integer,text,uuid,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'INTERNAL_UNBLOCK_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.adjust_inventory_unchecked(uuid,integer,text,uuid,uuid,jsonb,text)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'INTERNAL_ADJUSTMENT_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.block_inventory(uuid,integer,text,uuid,uuid,jsonb,text)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'PUBLIC_BLOCK_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.unblock_inventory(uuid,integer,text,uuid,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'PUBLIC_UNBLOCK_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.adjust_inventory(uuid,integer,text,uuid,uuid,jsonb,text)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'PUBLIC_ADJUSTMENT_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regclass('public.inventory_blocks') IS NULL
       OR to_regclass('public.inventory_block_movements') IS NULL
       OR to_regclass('public.inventory_movements') IS NULL
       OR to_regclass('public.inventory') IS NULL THEN
        RAISE EXCEPTION
            'INVENTORY_OPERATION_TABLE_NOT_FOUND';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_attribute
        WHERE attrelid = 'public.inventory_blocks'::REGCLASS
          AND attname = 'operation_key'
          AND NOT attisdropped
    ) THEN
        RAISE EXCEPTION
            'INVENTORY_BLOCK_OPERATION_KEY_NOT_FOUND';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_attribute
        WHERE attrelid =
            'public.inventory_block_movements'::REGCLASS
          AND attname = 'operation_key'
          AND NOT attisdropped
    ) THEN
        RAISE EXCEPTION
            'INVENTORY_BLOCK_MOVEMENT_OPERATION_KEY_NOT_FOUND';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_attribute
        WHERE attrelid = 'public.inventory_movements'::REGCLASS
          AND attname = 'operation_key'
          AND NOT attisdropped
    ) THEN
        RAISE EXCEPTION
            'INVENTORY_MOVEMENT_OPERATION_KEY_NOT_FOUND';
    END IF;
END;
$$;


COMMIT;
