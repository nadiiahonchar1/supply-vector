BEGIN;

-- =========================================================
-- 1. TRIP COMPLETION PERMISSION
-- =========================================================

INSERT INTO public.permissions (code, name)
VALUES (
    'trip_complete',
    'Confirm trip completion'
)
ON CONFLICT (code) DO NOTHING;


-- =========================================================
-- 2. IMMUTABLE TRIP COMPLETION CONFIRMATIONS
-- =========================================================

CREATE TABLE public.trip_completion_confirmations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    trip_id UUID NOT NULL UNIQUE
        REFERENCES public.trips(id) ON DELETE RESTRICT,

    route_version INTEGER NOT NULL
        CHECK (route_version > 0),

    completed_by UUID NOT NULL
        REFERENCES public.users(id) ON DELETE RESTRICT,

    operation_key UUID NOT NULL UNIQUE,

    completed_at TIMESTAMPTZ NOT NULL,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_trip_completion_route_version
        FOREIGN KEY (trip_id, route_version)
        REFERENCES public.trip_route_versions (
            trip_id,
            version_number
        )
        ON DELETE RESTRICT
);

CREATE INDEX idx_trip_completion_confirmations_actor
    ON public.trip_completion_confirmations (
        completed_by,
        completed_at DESC
    );


CREATE OR REPLACE FUNCTION public.prevent_trip_completion_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'TRIP_COMPLETION_HISTORY_IS_IMMUTABLE';
END;
$$;


CREATE TRIGGER trg_trip_completion_confirmations_immutable
BEFORE UPDATE OR DELETE
ON public.trip_completion_confirmations
FOR EACH ROW
EXECUTE FUNCTION public.prevent_trip_completion_mutation();


-- =========================================================
-- 3. CHECK WHETHER USER CAN COMPLETE A TRIP
-- =========================================================

CREATE OR REPLACE FUNCTION public.user_can_complete_trip(
    p_user_id UUID,
    p_trip_id UUID
)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
    SELECT
        EXISTS (
            SELECT 1
            FROM public.trips t
            JOIN public.employees e
                ON e.id = t.driver_id
            JOIN public.users u
                ON u.id = e.user_id
            WHERE t.id = p_trip_id
              AND u.id = p_user_id
              AND u.is_active = TRUE
              AND u.deleted_at IS NULL
              AND e.is_active = TRUE
        )
        OR
        EXISTS (
            SELECT 1
            FROM public.users u
            JOIN public.user_roles ur
                ON ur.user_id = u.id
            JOIN public.role_permissions rp
                ON rp.role_id = ur.role_id
            JOIN public.permissions p
                ON p.id = rp.permission_id
            WHERE u.id = p_user_id
              AND u.is_active = TRUE
              AND u.deleted_at IS NULL
              AND p.code = 'trip_complete'
        );
$$;


-- =========================================================
-- 4. REQUIRE ARRIVAL BEFORE PHYSICAL CARGO RECEIPT
-- =========================================================

CREATE OR REPLACE FUNCTION public.assert_shipment_destination_arrived(
    p_shipment_item_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_shipment RECORD;
BEGIN
    SELECT
        s.id,
        s.trip_id,
        s.destination_storage_point_id
    INTO v_shipment
    FROM public.shipment_items si
    JOIN public.shipments s
        ON s.id = si.shipment_id
    WHERE si.id = p_shipment_item_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    IF v_shipment.trip_id IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_NOT_ASSIGNED_TO_TRIP';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.trip_stops ts
        JOIN public.trip_stop_execution_events tse
            ON tse.trip_stop_id = ts.id
           AND tse.trip_id = ts.trip_id
        WHERE ts.trip_id = v_shipment.trip_id
          AND ts.storage_point_id =
              v_shipment.destination_storage_point_id
          AND ts.actual_arrival_at IS NOT NULL
          AND ts.actual_departure_at IS NULL
          AND tse.action = 'arrival'
    ) THEN
        RAISE EXCEPTION
            'SHIPMENT_DESTINATION_NOT_CURRENTLY_VISITED';
    END IF;
END;
$$;


CREATE OR REPLACE FUNCTION public.validate_shipment_receipt_at_destination()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.operation_type = 'receive' THEN
        PERFORM public.assert_shipment_destination_arrived(
            NEW.shipment_item_id
        );
    END IF;

    RETURN NEW;
END;
$$;


DROP TRIGGER IF EXISTS
    shipment_receipt_requires_destination_arrival
ON public.shipment_cargo_operations;

CREATE TRIGGER shipment_receipt_requires_destination_arrival
BEFORE INSERT
ON public.shipment_cargo_operations
FOR EACH ROW
EXECUTE FUNCTION public.validate_shipment_receipt_at_destination();


-- =========================================================
-- 5. PREVENT DEPARTURE FROM A DESTINATION WITH UNRESOLVED
--    PHYSICAL CARGO
--
-- The trigger runs when 0062 records a stop departure.
-- The trip row is already locked by that workflow.
-- =========================================================

CREATE OR REPLACE FUNCTION public.assert_trip_stop_cargo_resolved(
    p_trip_id UUID,
    p_storage_point_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_item RECORD;
    v_balance RECORD;
BEGIN
    FOR v_item IN
        SELECT
            si.id AS shipment_item_id,
            s.id AS shipment_id
        FROM public.shipments s
        JOIN public.shipment_items si
            ON si.shipment_id = s.id
        WHERE s.trip_id = p_trip_id
          AND s.destination_storage_point_id =
              p_storage_point_id
        ORDER BY s.id, si.id
    LOOP
        PERFORM public.assert_shipment_item_cargo_balance(
            v_item.shipment_item_id
        );

        SELECT *
        INTO v_balance
        FROM public.get_shipment_item_physical_cargo_balance(
            v_item.shipment_item_id
        );

        IF NOT FOUND THEN
            RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
        END IF;

        IF v_balance.unresolved_quantity <> 0 THEN
            RAISE EXCEPTION
                'TRIP_STOP_HAS_UNRESOLVED_DESTINATION_CARGO';
        END IF;
    END LOOP;
END;
$$;


CREATE OR REPLACE FUNCTION public.validate_trip_stop_cargo_before_departure()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.actual_departure_at IS NOT NULL
       AND OLD.actual_departure_at IS NULL THEN

        IF NEW.actual_arrival_at IS NULL THEN
            RAISE EXCEPTION
                'TRIP_STOP_ARRIVAL_REQUIRED_BEFORE_DEPARTURE';
        END IF;

        PERFORM public.assert_trip_stop_cargo_resolved(
            NEW.trip_id,
            NEW.storage_point_id
        );
    END IF;

    RETURN NEW;
END;
$$;


DROP TRIGGER IF EXISTS
    trip_stop_cargo_departure_guard
ON public.trip_stops;

CREATE TRIGGER trip_stop_cargo_departure_guard
BEFORE UPDATE OF actual_departure_at
ON public.trip_stops
FOR EACH ROW
EXECUTE FUNCTION public.validate_trip_stop_cargo_before_departure();


-- =========================================================
-- 6. ASSERT COMPLETE TRIP EXECUTION
-- =========================================================

CREATE OR REPLACE FUNCTION public.assert_trip_execution_complete(
    p_trip_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_trip RECORD;
    v_last_stop RECORD;
    v_stop RECORD;
    v_shipment RECORD;
    v_item RECORD;
    v_balance RECORD;
BEGIN
    SELECT
        t.id,
        t.status,
        t.actual_departure_at
    INTO v_trip
    FROM public.trips t
    WHERE t.id = p_trip_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_NOT_FOUND';
    END IF;

    IF v_trip.status <> 'in_transit' THEN
        RAISE EXCEPTION 'TRIP_NOT_IN_TRANSIT';
    END IF;

    IF v_trip.actual_departure_at IS NULL THEN
        RAISE EXCEPTION 'TRIP_DEPARTURE_NOT_CONFIRMED';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.trip_departure_confirmations tdc
        WHERE tdc.trip_id = p_trip_id
    ) THEN
        RAISE EXCEPTION 'TRIP_DEPARTURE_CONFIRMATION_NOT_FOUND';
    END IF;


    -- -----------------------------------------------------
    -- A trip must have at least one stop.
    -- -----------------------------------------------------

    SELECT
        ts.id,
        ts.sequence_number,
        ts.storage_point_id,
        ts.actual_arrival_at,
        ts.actual_departure_at
    INTO v_last_stop
    FROM public.trip_stops ts
    WHERE ts.trip_id = p_trip_id
    ORDER BY ts.sequence_number DESC
    LIMIT 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_HAS_NO_STOPS';
    END IF;


    -- -----------------------------------------------------
    -- Every stop must have an arrival confirmation.
    -- Every stop except the last one must also have a
    -- departure confirmation.
    -- -----------------------------------------------------

    FOR v_stop IN
        SELECT
            ts.id,
            ts.sequence_number,
            ts.actual_arrival_at,
            ts.actual_departure_at
        FROM public.trip_stops ts
        WHERE ts.trip_id = p_trip_id
        ORDER BY ts.sequence_number
    LOOP
        IF v_stop.actual_arrival_at IS NULL
           OR NOT EXISTS (
                SELECT 1
                FROM public.trip_stop_execution_events tse
                WHERE tse.trip_id = p_trip_id
                  AND tse.trip_stop_id = v_stop.id
                  AND tse.action = 'arrival'
           ) THEN
            RAISE EXCEPTION
                'TRIP_HAS_STOP_WITHOUT_ARRIVAL_CONFIRMATION';
        END IF;

        IF v_stop.sequence_number < v_last_stop.sequence_number THEN

            IF v_stop.actual_departure_at IS NULL
               OR NOT EXISTS (
                    SELECT 1
                    FROM public.trip_stop_execution_events tse
                    WHERE tse.trip_id = p_trip_id
                      AND tse.trip_stop_id = v_stop.id
                      AND tse.action = 'departure'
               ) THEN
                RAISE EXCEPTION
                    'TRIP_HAS_STOP_WITHOUT_DEPARTURE_CONFIRMATION';
            END IF;

        ELSE

            IF v_stop.actual_departure_at IS NOT NULL
               OR EXISTS (
                    SELECT 1
                    FROM public.trip_stop_execution_events tse
                    WHERE tse.trip_id = p_trip_id
                      AND tse.trip_stop_id = v_stop.id
                      AND tse.action = 'departure'
               ) THEN
                RAISE EXCEPTION
                    'FINAL_TRIP_STOP_MUST_NOT_HAVE_DEPARTURE';
            END IF;

        END IF;
    END LOOP;


    -- -----------------------------------------------------
    -- Every shipment assigned to the trip must have
    -- internally consistent cargo balances.
    -- No physically loaded cargo may remain unresolved.
    -- -----------------------------------------------------

    FOR v_shipment IN
        SELECT s.id
        FROM public.shipments s
        WHERE s.trip_id = p_trip_id
        ORDER BY s.id
    LOOP
        PERFORM public.assert_shipment_cargo_integrity(
            v_shipment.id
        );

        FOR v_item IN
            SELECT si.id
            FROM public.shipment_items si
            WHERE si.shipment_id = v_shipment.id
            ORDER BY si.id
        LOOP
            SELECT *
            INTO v_balance
            FROM public.get_shipment_item_physical_cargo_balance(
                v_item.id
            );

            IF v_balance.unresolved_quantity <> 0 THEN
                RAISE EXCEPTION
                    'TRIP_HAS_UNRESOLVED_PHYSICAL_CARGO';
            END IF;
        END LOOP;
    END LOOP;
END;
$$;


-- =========================================================
-- 7. CONTROLLED TRIP COMPLETION
-- =========================================================

CREATE OR REPLACE FUNCTION public.complete_trip(
    p_trip_id UUID,
    p_user_id UUID,
    p_operation_key UUID
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_trip RECORD;
    v_existing RECORD;

    v_confirmation_id UUID;
    v_completed_at TIMESTAMPTZ;
BEGIN
    IF p_trip_id IS NULL
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'TRIP_COMPLETION_PARAMETERS_REQUIRED';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    -- The trip is locked before shipment and cargo validation.
    -- Cargo-operation workflows acquire the trip lock first.
    SELECT *
    INTO v_trip
    FROM public.trips
    WHERE id = p_trip_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_NOT_FOUND';
    END IF;


    -- Idempotency.
    SELECT *
    INTO v_existing
    FROM public.trip_completion_confirmations
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.trip_id IS DISTINCT FROM p_trip_id
           OR v_existing.completed_by IS DISTINCT FROM p_user_id THEN
            RAISE EXCEPTION 'OPERATION_KEY_PAYLOAD_MISMATCH';
        END IF;

        RETURN v_existing.id;
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.trip_completion_confirmations
        WHERE trip_id = p_trip_id
    ) THEN
        RAISE EXCEPTION 'TRIP_COMPLETION_ALREADY_CONFIRMED';
    END IF;

    IF v_trip.status <> 'in_transit' THEN
        RAISE EXCEPTION 'TRIP_MUST_BE_IN_TRANSIT';
    END IF;

    IF NOT public.user_can_complete_trip(
        p_user_id,
        p_trip_id
    ) THEN
        RAISE EXCEPTION 'TRIP_COMPLETION_PERMISSION_REQUIRED';
    END IF;


    -- Validate the complete route execution and cargo balance.
    PERFORM public.assert_trip_execution_complete(
        p_trip_id
    );

    v_completed_at := clock_timestamp();


    -- Transition to the terminal trip state.
    -- Existing cargo-integrity triggers remain active.
    UPDATE public.trips
    SET
        status = 'delivered',
        completed_at = v_completed_at,
        updated_by = p_user_id,
        updated_at = v_completed_at
    WHERE id = p_trip_id;


    -- Store immutable completion confirmation.
    INSERT INTO public.trip_completion_confirmations (
        trip_id,
        route_version,
        completed_by,
        operation_key,
        completed_at
    )
    VALUES (
        p_trip_id,
        v_trip.route_version,
        p_user_id,
        p_operation_key,
        v_completed_at
    )
    RETURNING id
    INTO v_confirmation_id;


    -- Record the trip lifecycle event.
    INSERT INTO public.trip_events (
        trip_id,
        event_type,
        old_status,
        new_status,
        description,
        metadata,
        created_by
    )
    VALUES (
        p_trip_id,
        'completed',
        'in_transit',
        'delivered',
        'Trip execution and cargo reconciliation completed',
        jsonb_build_object(
            'route_version', v_trip.route_version,
            'completion_confirmation_id', v_confirmation_id,
            'completed_at', v_completed_at
        ),
        p_user_id
    );

    RETURN v_confirmation_id;
END;
$$;


-- =========================================================
-- 8. TRIP COMPLETION SUMMARY VIEW
-- =========================================================

CREATE OR REPLACE VIEW public.v_trip_cargo_completion AS
SELECT
    t.id AS trip_id,
    t.trip_number,
    t.status AS trip_status,
    t.actual_departure_at,
    t.completed_at,

    COUNT(DISTINCT s.id)::BIGINT AS shipment_count,

    COUNT(DISTINCT si.id)::BIGINT AS shipment_item_count,

    COALESCE(
        SUM(balance.loaded_quantity),
        0
    )::BIGINT AS loaded_quantity,

    COALESCE(
        SUM(balance.received_quantity),
        0
    )::BIGINT AS received_quantity,

    COALESCE(
        SUM(balance.returned_quantity),
        0
    )::BIGINT AS returned_quantity,

    COALESCE(
        SUM(balance.lost_quantity),
        0
    )::BIGINT AS lost_quantity,

    COALESCE(
        SUM(balance.written_off_quantity),
        0
    )::BIGINT AS written_off_quantity,

    COALESCE(
        SUM(balance.unresolved_quantity),
        0
    )::BIGINT AS unresolved_quantity,

    COUNT(DISTINCT ts.id)::BIGINT AS stop_count,

    COUNT(DISTINCT ts.id) FILTER (
        WHERE ts.actual_arrival_at IS NOT NULL
    )::BIGINT AS arrived_stop_count,

    COUNT(DISTINCT ts.id) FILTER (
        WHERE ts.actual_departure_at IS NOT NULL
    )::BIGINT AS departed_stop_count,

    EXISTS (
        SELECT 1
        FROM public.trip_completion_confirmations tcc
        WHERE tcc.trip_id = t.id
    ) AS completion_confirmed

FROM public.trips t

LEFT JOIN public.shipments s
    ON s.trip_id = t.id

LEFT JOIN public.shipment_items si
    ON si.shipment_id = s.id

LEFT JOIN LATERAL
    public.get_shipment_item_physical_cargo_balance(si.id) balance
    ON TRUE

LEFT JOIN public.trip_stops ts
    ON ts.trip_id = t.id

GROUP BY
    t.id,
    t.trip_number,
    t.status,
    t.actual_departure_at,
    t.completed_at;


-- =========================================================
-- 9. FUNCTION PRIVILEGES
-- =========================================================

REVOKE ALL ON FUNCTION
    public.complete_trip(UUID, UUID, UUID)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.user_can_complete_trip(UUID, UUID)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.assert_trip_execution_complete(UUID)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.assert_trip_stop_cargo_resolved(UUID, UUID)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.assert_shipment_destination_arrived(UUID)
FROM PUBLIC;


-- =========================================================
-- 10. DEPENDENCY VERIFICATION
-- =========================================================

DO $$
BEGIN
    IF to_regclass('public.trips') IS NULL
       OR to_regclass('public.trip_stops') IS NULL
       OR to_regclass('public.trip_events') IS NULL
       OR to_regclass('public.trip_stop_execution_events') IS NULL
       OR to_regclass('public.trip_departure_confirmations') IS NULL
       OR to_regclass('public.trip_route_versions') IS NULL
       OR to_regclass('public.shipments') IS NULL
       OR to_regclass('public.shipment_items') IS NULL
       OR to_regclass('public.shipment_cargo_operations') IS NULL
       OR to_regclass('public.trip_completion_confirmations') IS NULL THEN
        RAISE EXCEPTION
            'TRIP_CARGO_COMPLETION_DEPENDENCY_TABLE_MISSING';
    END IF;

    IF to_regprocedure(
        'public.get_shipment_item_physical_cargo_balance(uuid)'
    ) IS NULL
       OR to_regprocedure(
        'public.assert_shipment_item_cargo_balance(uuid)'
    ) IS NULL
       OR to_regprocedure(
        'public.assert_shipment_cargo_integrity(uuid)'
    ) IS NULL
       OR to_regprocedure(
        'public.user_can_complete_trip(uuid,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'TRIP_CARGO_COMPLETION_DEPENDENCY_FUNCTION_MISSING';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_trigger
        WHERE tgname = 'shipment_receipt_requires_destination_arrival'
          AND tgrelid =
              'public.shipment_cargo_operations'::REGCLASS
          AND NOT tgisinternal
    ) THEN
        RAISE EXCEPTION
            'SHIPMENT_DESTINATION_ARRIVAL_GUARD_NOT_FOUND';
    END IF;
END;
$$;

COMMIT;