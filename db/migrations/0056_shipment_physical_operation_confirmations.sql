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
    v_operation_type TEXT;
    v_storage_point_status TEXT;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'CARGO_OPERATIONS_ARE_IMMUTABLE';
    END IF;

    IF NEW.operation_type NOT IN (
        'load',
        'unload_before_departure',
        'receive',
        'return'
    ) THEN
        RETURN NEW;
    END IF;

    IF NEW.operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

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
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    CASE NEW.operation_type
        WHEN 'load' THEN
            v_storage_point_id :=
                v_shipment.source_storage_point_id;
            v_operation_type := 'shipment_load';

        WHEN 'unload_before_departure' THEN
            v_storage_point_id :=
                v_shipment.source_storage_point_id;
            v_operation_type := 'shipment_unload';

        WHEN 'receive' THEN
            v_storage_point_id :=
                v_shipment.destination_storage_point_id;
            v_operation_type := 'shipment_receive';

        WHEN 'return' THEN
            v_storage_point_id := NEW.storage_point_id;
            v_operation_type := 'shipment_return';

        ELSE
            RETURN NEW;
    END CASE;

    IF v_storage_point_id IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_STORAGE_POINT_REQUIRED';
    END IF;

    SELECT status
    INTO v_storage_point_status
    FROM storage_points
    WHERE id = v_storage_point_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'STORAGE_POINT_NOT_FOUND';
    END IF;

    IF v_storage_point_status = 'closed'
       AND v_operation_type IN (
           'shipment_load',
           'shipment_unload'
       )
       AND v_shipment.request_type = 'closure_salvage' THEN
        RETURN NEW;
    END IF;

    PERFORM assert_storage_point_physical_operation(
        v_storage_point_id,
        v_operation_type,
        NEW.operation_key
    );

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
-- 4. VERIFY REQUIRED GUARD FUNCTION
-- =========================================================

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_proc p
        JOIN pg_namespace n
            ON n.oid = p.pronamespace
        WHERE p.proname =
            'assert_storage_point_physical_operation'
          AND pg_get_function_identity_arguments(p.oid) =
            'p_storage_point_id uuid, p_operation_type text, p_operation_key uuid'
    ) THEN
        RAISE EXCEPTION
            'PHYSICAL_OPERATION_GUARD_FUNCTION_NOT_FOUND';
    END IF;
END;
$$;