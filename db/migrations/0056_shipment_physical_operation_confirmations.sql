BEGIN;


-- =========================================================
-- 1. VALIDATE STORAGE-POINT CONFIRMATION FOR CARGO OPERATIONS
-- =========================================================

CREATE OR REPLACE FUNCTION validate_shipment_storage_point_confirmation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_shipment RECORD;
    v_storage_point_id UUID;
    v_point_role TEXT;
    v_operation_type TEXT;
    v_point_status TEXT;
BEGIN
    IF NEW.operation_type NOT IN (
        'load',
        'unload_before_departure',
        'receive',
        'return'
    ) THEN
        RETURN NEW;
    END IF;

    IF NEW.operation_key IS NULL THEN
        RAISE EXCEPTION
            'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    -- Resolve shipment and request without acquiring locks.
    -- The preceding cargo-integrity triggers are responsible
    -- for the logistics entity lock order.
    SELECT
        s.id,
        s.source_storage_point_id,
        s.destination_storage_point_id,
        tr.request_type
    INTO v_shipment
    FROM shipment_items si
    JOIN shipments s
        ON s.id = si.shipment_id
    JOIN transfer_requests tr
        ON tr.id = s.transfer_request_id
    WHERE si.id = NEW.shipment_item_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'SHIPMENT_ITEM_NOT_FOUND';
    END IF;


    -- -----------------------------------------------------
    -- Resolve physical operation point and confirmation type
    -- -----------------------------------------------------

    CASE NEW.operation_type

        WHEN 'load' THEN
            v_point_role := 'source';
            v_operation_type := 'shipment_load';
            v_storage_point_id :=
                v_shipment.source_storage_point_id;

        WHEN 'unload_before_departure' THEN
            v_point_role := 'source';
            v_operation_type := 'shipment_unload';
            v_storage_point_id :=
                v_shipment.source_storage_point_id;

        WHEN 'receive' THEN
            v_point_role := 'destination';
            v_operation_type := 'shipment_receive';
            v_storage_point_id :=
                v_shipment.destination_storage_point_id;

        WHEN 'return' THEN
            v_point_role := NULL;
            v_operation_type := 'shipment_return';
            v_storage_point_id := NEW.storage_point_id;

        ELSE
            RETURN NEW;

    END CASE;

    IF v_storage_point_id IS NULL THEN
        RAISE EXCEPTION
            'SHIPMENT_STORAGE_POINT_REQUIRED';
    END IF;


    -- -----------------------------------------------------
    -- Closure salvage loading exception
    -- -----------------------------------------------------

    IF NEW.operation_type = 'load'
       AND v_shipment.request_type = 'closure_salvage' THEN

        SELECT sp.status
        INTO v_point_status
        FROM storage_points sp
        WHERE sp.id = v_storage_point_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION
                'SOURCE_STORAGE_POINT_NOT_FOUND';
        END IF;

        -- Closure salvage has its own approval, inspection,
        -- reservation and release workflow. A closed point
        -- cannot use the ordinary unavailable-point
        -- confirmation mechanism.
        IF v_point_status = 'closed' THEN
            RETURN NEW;
        END IF;
    END IF;


    -- -----------------------------------------------------
    -- Require confirmation for the actual physical point
    -- -----------------------------------------------------

    IF v_point_role IS NOT NULL THEN

        PERFORM assert_shipment_storage_point_operation(
            v_shipment.id,
            v_point_role,
            v_operation_type,
            NEW.operation_key
        );

    ELSE

        PERFORM assert_storage_point_physical_operation(
            v_storage_point_id,
            v_operation_type,
            NEW.operation_key
        );

    END IF;

    RETURN NEW;
END;
$$;


-- =========================================================
-- 2. ATTACH CONFIRMATION GUARD TO CARGO JOURNAL
-- =========================================================

DROP TRIGGER IF EXISTS
    shipment_storage_point_confirmation_guard
ON shipment_cargo_operations;

CREATE TRIGGER shipment_storage_point_confirmation_guard
BEFORE INSERT
ON shipment_cargo_operations
FOR EACH ROW
EXECUTE FUNCTION validate_shipment_storage_point_confirmation();


-- =========================================================
-- 3. INDEX CONFIRMATION LOOKUPS
-- =========================================================

CREATE INDEX IF NOT EXISTS
    idx_storage_point_operation_confirmations_lookup
ON storage_point_operation_confirmations (
    storage_point_id,
    operation_type,
    operation_key
);


-- =========================================================
-- 4. VERIFY REQUIRED FUNCTIONS AND TABLE STRUCTURE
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
        'public.assert_shipment_storage_point_operation(uuid,text,text,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'SHIPMENT_STORAGE_POINT_GUARD_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.assert_storage_point_operation_confirmed(uuid,text,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'STORAGE_POINT_CONFIRMATION_ASSERTION_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.shipment_cargo_operations'
    ) IS NULL THEN
        RAISE EXCEPTION
            'SHIPMENT_CARGO_OPERATIONS_TABLE_NOT_FOUND';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_attribute
        WHERE attrelid =
            'public.shipment_cargo_operations'::REGCLASS
          AND attname = 'operation_key'
          AND NOT attisdropped
    ) THEN
        RAISE EXCEPTION
            'SHIPMENT_CARGO_OPERATION_KEY_COLUMN_NOT_FOUND';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_attribute
        WHERE attrelid =
            'public.shipment_cargo_operations'::REGCLASS
          AND attname = 'storage_point_id'
          AND NOT attisdropped
    ) THEN
        RAISE EXCEPTION
            'SHIPMENT_CARGO_STORAGE_POINT_COLUMN_NOT_FOUND';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_trigger
        WHERE tgname =
            'shipment_storage_point_confirmation_guard'
          AND tgrelid =
            'public.shipment_cargo_operations'::REGCLASS
          AND NOT tgisinternal
    ) THEN
        RAISE EXCEPTION
            'SHIPMENT_STORAGE_POINT_CONFIRMATION_TRIGGER_NOT_FOUND';
    END IF;
END;
$$;


COMMIT;
