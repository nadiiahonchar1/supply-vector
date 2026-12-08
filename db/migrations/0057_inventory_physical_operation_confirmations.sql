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
-- 2. BLOCK INVENTORY WITH STORAGE-POINT CONFIRMATION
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
    v_existing_id UUID;
BEGIN
    IF p_operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    -- Idempotent retries do not perform a new physical operation.
    SELECT id
    INTO v_existing_id
    FROM public.inventory_blocks
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        RETURN public.block_inventory_unchecked(
            p_inventory_id,
            p_quantity,
            p_reason,
            p_user_id,
            p_operation_key,
            p_reservation_releases,
            p_comment
        );
    END IF;

    -- Canonical lock order:
    -- transfer requests -> request items -> source allocations
    -- -> storage point -> inventory -> inventory block.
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
-- 3. UNBLOCK INVENTORY WITH STORAGE-POINT CONFIRMATION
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
    v_existing_id UUID;
BEGIN
    IF p_operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    -- An existing journal entry is an idempotent retry.
    SELECT id
    INTO v_existing_id
    FROM public.inventory_block_movements
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        RETURN public.unblock_inventory_unchecked(
            p_block_id,
            p_quantity,
            p_reason,
            p_user_id,
            p_operation_key
        );
    END IF;

    -- Resolve the point without locking child records.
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

    -- The confirmation assertion locks the storage point.
    -- The internal implementation then locks inventory and block.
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
-- 4. ADJUST INVENTORY WITH STORAGE-POINT CONFIRMATION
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
    v_existing_id UUID;
BEGIN
    IF p_operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    -- Idempotent retries do not perform a new physical operation.
    SELECT id
    INTO v_existing_id
    FROM public.inventory_movements
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        RETURN public.adjust_inventory_unchecked(
            p_inventory_id,
            p_actual_quantity,
            p_reason,
            p_user_id,
            p_operation_key,
            p_reservation_releases,
            p_accounting_act_number
        );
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
-- 6. VERIFY REQUIRED FUNCTIONS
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
END;
$$;


COMMIT;
