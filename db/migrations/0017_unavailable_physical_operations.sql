-- =========================================================
-- 1. CONFIRM A PHYSICAL OPERATION
-- =========================================================

CREATE OR REPLACE FUNCTION confirm_storage_point_operation(
    p_storage_point_id UUID,
    p_operation_type TEXT,
    p_operation_key UUID,
    p_employee_id UUID,
    p_comment TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_point_status TEXT;
    v_existing RECORD;
    v_confirmation_id UUID;
BEGIN
    IF p_storage_point_id IS NULL
       OR p_operation_type IS NULL
       OR BTRIM(p_operation_type) = ''
       OR p_operation_key IS NULL
       OR p_employee_id IS NULL THEN
        RAISE EXCEPTION USING
            ERRCODE = 'P0001',
            MESSAGE = 'INVALID_STORAGE_POINT_CONFIRMATION_ARGUMENTS';
    END IF;

    IF p_comment IS NOT NULL
       AND BTRIM(p_comment) = '' THEN
        RAISE EXCEPTION USING
            ERRCODE = 'P0001',
            MESSAGE = 'INVALID_CONFIRMATION_COMMENT';
    END IF;

    IF p_operation_type NOT IN (
        'shipment_load',
        'shipment_unload',
        'shipment_receive',
        'shipment_return',
        'inventory_block',
        'inventory_unblock',
        'inventory_adjustment'
    ) THEN
        RAISE EXCEPTION USING
            ERRCODE = 'P0001',
            MESSAGE = 'UNSUPPORTED_PHYSICAL_OPERATION_TYPE';
    END IF;

    -- Serialize confirmations and physical operations for
    -- this storage point.
    SELECT sp.status
    INTO v_point_status
    FROM storage_points sp
    WHERE sp.id = p_storage_point_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION USING
            ERRCODE = 'P0001',
            MESSAGE = 'STORAGE_POINT_NOT_FOUND';
    END IF;

    IF v_point_status <> 'unavailable' THEN
        RAISE EXCEPTION USING
            ERRCODE = 'P0001',
            MESSAGE = 'CONFIRMATION_REQUIRES_UNAVAILABLE_STORAGE_POINT';
    END IF;

    -- The employee must currently be active and assigned
    -- as a responsible person for this storage point.
    IF NOT EXISTS (
        SELECT 1
        FROM storage_point_responsibles spr
        JOIN employees e
          ON e.id = spr.employee_id
        WHERE spr.storage_point_id = p_storage_point_id
          AND spr.employee_id = p_employee_id
          AND spr.valid_from <= CURRENT_DATE
          AND (
              spr.valid_until IS NULL
              OR spr.valid_until >= CURRENT_DATE
          )
          AND e.is_active = TRUE
    ) THEN
        RAISE EXCEPTION USING
            ERRCODE = 'P0001',
            MESSAGE = 'ACTIVE_STORAGE_POINT_RESPONSIBLE_REQUIRED';
    END IF;

    -- Idempotency for the same employee and operation.
    SELECT c.*
    INTO v_existing
    FROM storage_point_operation_confirmations c
    WHERE c.storage_point_id = p_storage_point_id
      AND c.operation_type = p_operation_type
      AND c.operation_key = p_operation_key
      AND c.confirmed_by = p_employee_id;

    IF FOUND THEN
        IF v_existing.comment IS DISTINCT FROM p_comment THEN
            RAISE EXCEPTION USING
                ERRCODE = 'P0001',
                MESSAGE = 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.id;
    END IF;

    INSERT INTO storage_point_operation_confirmations (
        storage_point_id,
        operation_type,
        operation_key,
        confirmed_by,
        comment
    )
    VALUES (
        p_storage_point_id,
        p_operation_type,
        p_operation_key,
        p_employee_id,
        p_comment
    )
    ON CONFLICT (
        storage_point_id,
        operation_type,
        operation_key,
        confirmed_by
    )
    DO NOTHING
    RETURNING id
    INTO v_confirmation_id;

    -- Handle a concurrent identical confirmation.
    IF v_confirmation_id IS NULL THEN
        SELECT c.id, c.comment
        INTO v_existing
        FROM storage_point_operation_confirmations c
        WHERE c.storage_point_id = p_storage_point_id
          AND c.operation_type = p_operation_type
          AND c.operation_key = p_operation_key
          AND c.confirmed_by = p_employee_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION USING
                ERRCODE = 'P0001',
                MESSAGE = 'STORAGE_POINT_CONFIRMATION_CREATION_FAILED';
        END IF;

        IF v_existing.comment IS DISTINCT FROM p_comment THEN
            RAISE EXCEPTION USING
                ERRCODE = 'P0001',
                MESSAGE = 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.id;
    END IF;

    RETURN v_confirmation_id;
END;
$$;


-- =========================================================
-- 2. VERIFY REQUIRED CONFIRMATION FUNCTIONS
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.assert_storage_point_operation_confirmed(uuid,text,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'STORAGE_POINT_OPERATION_ASSERTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.assert_storage_point_physical_operation(uuid,text,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'STORAGE_POINT_PHYSICAL_OPERATION_GUARD_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.confirm_storage_point_operation(uuid,text,uuid,uuid,text)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'STORAGE_POINT_OPERATION_CONFIRMATION_FUNCTION_NOT_FOUND';
    END IF;
END;
$$;