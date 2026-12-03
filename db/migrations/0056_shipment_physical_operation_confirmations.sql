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
            v_operation_type := 'shipment_return';
            v_storage_point_id := NEW.storage_point_id;

        ELSE
            RETURN NEW;
    END CASE;

    IF v_storage_point_id IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_STORAGE_POINT_REQUIRED';
    END IF;

    IF NEW.operation_type = 'load'
       AND v_shipment.request_type = 'closure_salvage'
       AND v_point_role = 'source'
       AND EXISTS (
           SELECT 1
           FROM storage_points sp
           WHERE sp.id = v_storage_point_id
             AND sp.status = 'closed'
       ) THEN
        RETURN NEW;
    END IF;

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
-- 4. VERIFY REQUIRED GUARD FUNCTIONS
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
        'assert_shipment_storage_point_operation(uuid,text,text,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'SHIPMENT_STORAGE_POINT_GUARD_FUNCTION_NOT_FOUND';
    END IF;
END;
$$;