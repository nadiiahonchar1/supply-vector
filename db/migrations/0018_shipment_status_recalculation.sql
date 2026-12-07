-- =========================================================
-- 1. NORMALIZE SHIPMENT STATUS CONSTRAINT
-- =========================================================

ALTER TABLE shipments
    DROP CONSTRAINT IF EXISTS shipments_status_check;

ALTER TABLE shipments
    ADD CONSTRAINT shipments_status_check
    CHECK (
        status IN (
            'pending',
            'in_transit',
            'completed',
            'cancelled'
        )
    );


-- =========================================================
-- 2. RECALCULATE SHIPMENT STATUS
-- =========================================================

CREATE OR REPLACE FUNCTION recalculate_shipment_status(
    p_shipment_id UUID
)
RETURNS TEXT
LANGUAGE plpgsql
AS $$
DECLARE
    v_shipment RECORD;

    v_loaded_quantity BIGINT;
    v_unloaded_before_departure BIGINT;
    v_received_quantity BIGINT;
    v_returned_quantity BIGINT;
    v_lost_quantity BIGINT;
    v_written_off_quantity BIGINT;

    v_net_loaded_quantity BIGINT;
    v_resolved_quantity BIGINT;
    v_unresolved_quantity BIGINT;

    v_new_status TEXT;
    v_completed_at TIMESTAMPTZ;
BEGIN
    IF p_shipment_id IS NULL THEN
        RAISE EXCEPTION USING
            ERRCODE = 'P0001',
            MESSAGE = 'SHIPMENT_ID_REQUIRED';
    END IF;

    -- Lock shipment before recalculating its lifecycle state.
    SELECT
        s.id,
        s.status,
        s.completed_at
    INTO v_shipment
    FROM shipments s
    WHERE s.id = p_shipment_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION USING
            ERRCODE = 'P0001',
            MESSAGE = 'SHIPMENT_NOT_FOUND';
    END IF;

    -- Terminal states are not recalculated automatically.
    IF v_shipment.status IN ('completed', 'cancelled') THEN
        RETURN v_shipment.status;
    END IF;


    -- -----------------------------------------------------
    -- Calculate physical cargo movements.
    -- -----------------------------------------------------

    SELECT
        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'load'
            ),
            0
        ),

        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'unload_before_departure'
            ),
            0
        ),

        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'receive'
            ),
            0
        ),

        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'return'
            ),
            0
        ),

        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'loss'
            ),
            0
        ),

        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'writeoff'
            ),
            0
        )
    INTO
        v_loaded_quantity,
        v_unloaded_before_departure,
        v_received_quantity,
        v_returned_quantity,
        v_lost_quantity,
        v_written_off_quantity
    FROM shipment_items si
    JOIN shipment_cargo_operations sco
        ON sco.shipment_item_id = si.id
    WHERE si.shipment_id = p_shipment_id;


    -- -----------------------------------------------------
    -- Calculate the net quantity that actually departed.
    -- -----------------------------------------------------

    v_net_loaded_quantity :=
        v_loaded_quantity
        - v_unloaded_before_departure;

    IF v_net_loaded_quantity < 0 THEN
        RAISE EXCEPTION USING
            ERRCODE = 'P0001',
            MESSAGE = 'PRE_DEPARTURE_UNLOAD_EXCEEDS_LOADED_CARGO';
    END IF;


    -- -----------------------------------------------------
    -- Calculate resolved and unresolved cargo.
    -- -----------------------------------------------------

    v_resolved_quantity :=
        v_received_quantity
        + v_returned_quantity
        + v_lost_quantity
        + v_written_off_quantity;

    v_unresolved_quantity :=
        v_net_loaded_quantity
        - v_resolved_quantity;

    IF v_unresolved_quantity < 0 THEN
        RAISE EXCEPTION USING
            ERRCODE = 'P0001',
            MESSAGE = 'SHIPMENT_CARGO_BALANCE_INVALID';
    END IF;


    -- -----------------------------------------------------
    -- Determine the new shipment status.
    -- -----------------------------------------------------

    v_new_status := v_shipment.status;
    v_completed_at := v_shipment.completed_at;

    IF v_shipment.status = 'pending' THEN

        -- Loading and pre-departure unloading do not complete
        -- a shipment that has not departed.
        v_new_status := 'pending';
        v_completed_at := NULL;

    ELSIF v_shipment.status = 'in_transit' THEN

        IF v_net_loaded_quantity > 0
           AND v_unresolved_quantity = 0 THEN

            v_new_status := 'completed';
            v_completed_at := COALESCE(
                v_shipment.completed_at,
                NOW()
            );

        ELSE
            v_new_status := 'in_transit';
            v_completed_at := NULL;
        END IF;

    END IF;


    -- -----------------------------------------------------
    -- Persist the status and its lifecycle timestamp.
    -- -----------------------------------------------------

    IF v_new_status IS DISTINCT FROM v_shipment.status
       OR v_completed_at IS DISTINCT FROM v_shipment.completed_at THEN

        UPDATE shipments
        SET
            status = v_new_status,
            completed_at = v_completed_at,
            updated_at = NOW()
        WHERE id = p_shipment_id;

    END IF;

    RETURN v_new_status;
END;
$$;


-- =========================================================
-- 3. RECALCULATE AFTER A CARGO OPERATION
-- =========================================================

CREATE OR REPLACE FUNCTION trigger_recalculate_shipment_after_cargo_operation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_shipment_id UUID;
BEGIN
    SELECT si.shipment_id
    INTO v_shipment_id
    FROM shipment_items si
    WHERE si.id = NEW.shipment_item_id;

    IF NOT FOUND OR v_shipment_id IS NULL THEN
        RAISE EXCEPTION USING
            ERRCODE = 'P0001',
            MESSAGE = 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    PERFORM recalculate_shipment_status(v_shipment_id);

    RETURN NEW;
END;
$$;


-- =========================================================
-- 4. ATTACH STATUS RECALCULATION TRIGGER
-- =========================================================

DROP TRIGGER IF EXISTS shipment_cargo_status_recalculation
ON shipment_cargo_operations;

CREATE TRIGGER shipment_cargo_status_recalculation
AFTER INSERT
ON shipment_cargo_operations
FOR EACH ROW
EXECUTE FUNCTION trigger_recalculate_shipment_after_cargo_operation();


-- =========================================================
-- 5. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.recalculate_shipment_status(uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'SHIPMENT_STATUS_RECALCULATION_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.trigger_recalculate_shipment_after_cargo_operation()'
    ) IS NULL THEN
        RAISE EXCEPTION
            'SHIPMENT_CARGO_STATUS_TRIGGER_FUNCTION_NOT_FOUND';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_trigger t
        JOIN pg_class c
            ON c.oid = t.tgrelid
        JOIN pg_namespace n
            ON n.oid = c.relnamespace
        WHERE t.tgname = 'shipment_cargo_status_recalculation'
          AND c.relname = 'shipment_cargo_operations'
          AND n.nspname = 'public'
          AND NOT t.tgisinternal
    ) THEN
        RAISE EXCEPTION
            'SHIPMENT_CARGO_STATUS_RECALCULATION_TRIGGER_NOT_FOUND';
    END IF;
END;
$$;