-- =========================================================
-- 0015_salvage_shipment_execution.sql
-- =========================================================
-- Verifies shipment execution constraints established by
-- 0004_shipments.sql.
--
-- The base migration already creates the required constraints.
-- This migration intentionally avoids duplicate constraints
-- and redundant indexes.
-- =========================================================

DO $$
DECLARE
    v_definition TEXT;
    v_is_not_null BOOLEAN;
BEGIN
    -- -----------------------------------------------------
    -- 1. Shipment request must be mandatory
    -- -----------------------------------------------------

    SELECT a.attnotnull
    INTO v_is_not_null
    FROM pg_attribute a
    WHERE a.attrelid = 'public.shipments'::REGCLASS
      AND a.attname = 'transfer_request_id'
      AND NOT a.attisdropped;

    IF v_is_not_null IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION
            'SHIPMENTS_TRANSFER_REQUEST_ID_MUST_BE_NOT_NULL';
    END IF;


    -- -----------------------------------------------------
    -- 2. Shipment item source must be mandatory
    -- -----------------------------------------------------

    SELECT a.attnotnull
    INTO v_is_not_null
    FROM pg_attribute a
    WHERE a.attrelid = 'public.shipment_items'::REGCLASS
      AND a.attname = 'transfer_request_source_id'
      AND NOT a.attisdropped;

    IF v_is_not_null IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION
            'SHIPMENT_ITEM_SOURCE_MUST_BE_NOT_NULL';
    END IF;


    -- -----------------------------------------------------
    -- 3. Planned quantity must be positive
    -- -----------------------------------------------------

    SELECT pg_get_constraintdef(c.oid)
    INTO v_definition
    FROM pg_constraint c
    WHERE c.conrelid = 'public.shipment_items'::REGCLASS
      AND c.contype = 'c'
      AND pg_get_constraintdef(c.oid)
          ILIKE '%planned_quantity%';

    IF v_definition IS NULL
       OR v_definition NOT ILIKE '%> 0%' THEN
        RAISE EXCEPTION
            'SHIPMENT_PLANNED_QUANTITY_POSITIVE_CONSTRAINT_MISSING';
    END IF;


    -- -----------------------------------------------------
    -- 4. Shipment source must be unique within a shipment
    -- -----------------------------------------------------

    IF NOT EXISTS (
        SELECT 1
        FROM pg_index i
        JOIN pg_class t
          ON t.oid = i.indrelid
        JOIN pg_namespace n
          ON n.oid = t.relnamespace
        WHERE n.nspname = 'public'
          AND t.relname = 'shipment_items'
          AND i.indisunique
          AND i.indisvalid
          AND (
              SELECT array_agg(a.attname ORDER BY k.ordinality)
              FROM unnest(i.indkey) WITH ORDINALITY AS k(attnum, ordinality)
              JOIN pg_attribute a
                ON a.attrelid = i.indrelid
               AND a.attnum = k.attnum
              WHERE k.ordinality <= i.indnkeyatts
          ) = ARRAY[
              'shipment_id',
              'transfer_request_source_id'
          ]::NAME[]
    ) THEN
        RAISE EXCEPTION
            'SHIPMENT_SOURCE_UNIQUE_CONSTRAINT_MISSING';
    END IF;


    -- -----------------------------------------------------
    -- 5. Shipment source and destination must differ
    -- -----------------------------------------------------

    SELECT pg_get_constraintdef(c.oid)
    INTO v_definition
    FROM pg_constraint c
    WHERE c.conrelid = 'public.shipments'::REGCLASS
      AND c.contype = 'c'
      AND pg_get_constraintdef(c.oid)
          ILIKE '%source_storage_point_id%'
      AND pg_get_constraintdef(c.oid)
          ILIKE '%destination_storage_point_id%';

    IF v_definition IS NULL THEN
        RAISE EXCEPTION
            'SHIPMENT_STORAGE_POINT_DIFFERENCE_CONSTRAINT_MISSING';
    END IF;

END;
$$;