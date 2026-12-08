
BEGIN;

-- =========================================================
-- 1. PERMISSION
-- =========================================================

INSERT INTO public.permissions (code, name)
VALUES (
    'trip_stop_execute',
    'Execute trip stops'
)
ON CONFLICT (code) DO NOTHING;


-- =========================================================
-- 2. STOP EXECUTION HISTORY
-- =========================================================

CREATE TABLE public.trip_stop_execution_events (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    trip_id UUID NOT NULL
        REFERENCES public.trips(id) ON DELETE RESTRICT,

    trip_stop_id UUID NOT NULL,

    action TEXT NOT NULL
        CHECK (action IN ('arrival', 'departure')),

    performed_by UUID NOT NULL
        REFERENCES public.users(id) ON DELETE RESTRICT,

    operation_key UUID NOT NULL UNIQUE,

    occurred_at TIMESTAMPTZ NOT NULL,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_trip_stop_execution_stop
        FOREIGN KEY (trip_stop_id, trip_id)
        REFERENCES public.trip_stops(id, trip_id)
        ON DELETE RESTRICT,

    CONSTRAINT uq_trip_stop_execution_action
        UNIQUE (trip_stop_id, action),

    CONSTRAINT uq_trip_stop_execution_event_trip
        UNIQUE (id, trip_id)
);

CREATE INDEX idx_trip_stop_execution_trip
    ON public.trip_stop_execution_events (
        trip_id,
        occurred_at,
        id
    );

CREATE INDEX idx_trip_stop_execution_actor
    ON public.trip_stop_execution_events (
        performed_by,
        occurred_at DESC
    );


-- =========================================================
-- 3. IMMUTABLE EXECUTION HISTORY
-- =========================================================

CREATE OR REPLACE FUNCTION public.prevent_trip_stop_execution_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'TRIP_STOP_EXECUTION_HISTORY_IS_IMMUTABLE';
END;
$$;

CREATE TRIGGER trg_trip_stop_execution_events_immutable
BEFORE UPDATE OR DELETE
ON public.trip_stop_execution_events
FOR EACH ROW
EXECUTE FUNCTION public.prevent_trip_stop_execution_mutation();


-- =========================================================
-- 4. EXECUTION AUTHORIZATION
--
-- Assigned active driver or a user with the explicit
-- trip_stop_execute permission.
-- =========================================================

CREATE OR REPLACE FUNCTION public.user_can_execute_trip_stop(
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
              AND p.code = 'trip_stop_execute'
        );
$$;


-- =========================================================
-- 5. ASSERT STOP ORDER
--
-- Arrival:
-- - trip must be in transit;
-- - trip departure must be recorded;
-- - every previous stop must have been departed;
-- - no later stop may already have activity.
--
-- Departure:
-- - stop must already have an arrival;
-- - all previous stops must be completed;
-- - the final stop cannot be departed.
-- =========================================================

CREATE OR REPLACE FUNCTION public.assert_trip_stop_execution_order(
    p_trip_id UUID,
    p_trip_stop_id UUID,
    p_action TEXT
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_trip RECORD;
    v_stop RECORD;
    v_last_sequence INTEGER;
BEGIN
    IF p_action NOT IN ('arrival', 'departure') THEN
        RAISE EXCEPTION 'INVALID_TRIP_STOP_ACTION';
    END IF;

    SELECT
        status,
        actual_departure_at
    INTO v_trip
    FROM public.trips
    WHERE id = p_trip_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_NOT_FOUND';
    END IF;

    IF v_trip.status <> 'in_transit'
       OR v_trip.actual_departure_at IS NULL THEN
        RAISE EXCEPTION 'TRIP_MUST_BE_IN_TRANSIT';
    END IF;

    SELECT
        id,
        sequence_number,
        actual_arrival_at,
        actual_departure_at
    INTO v_stop
    FROM public.trip_stops
    WHERE id = p_trip_stop_id
      AND trip_id = p_trip_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_STOP_NOT_FOUND';
    END IF;

    SELECT MAX(sequence_number)
    INTO v_last_sequence
    FROM public.trip_stops
    WHERE trip_id = p_trip_id;

    IF v_last_sequence IS NULL THEN
        RAISE EXCEPTION 'TRIP_HAS_NO_STOPS';
    END IF;

    IF p_action = 'arrival' THEN

        IF v_stop.actual_arrival_at IS NOT NULL THEN
            RAISE EXCEPTION 'TRIP_STOP_ALREADY_ARRIVED';
        END IF;

        IF EXISTS (
            SELECT 1
            FROM public.trip_stops previous_stop
            WHERE previous_stop.trip_id = p_trip_id
              AND previous_stop.sequence_number
                    < v_stop.sequence_number
              AND (
                  previous_stop.actual_arrival_at IS NULL
                  OR previous_stop.actual_departure_at IS NULL
              )
        ) THEN
            RAISE EXCEPTION 'PREVIOUS_TRIP_STOP_NOT_COMPLETED';
        END IF;

        IF EXISTS (
            SELECT 1
            FROM public.trip_stops later_stop
            WHERE later_stop.trip_id = p_trip_id
              AND later_stop.sequence_number
                    > v_stop.sequence_number
              AND (
                  later_stop.actual_arrival_at IS NOT NULL
                  OR later_stop.actual_departure_at IS NOT NULL
              )
        ) THEN
            RAISE EXCEPTION 'LATER_TRIP_STOP_ALREADY_STARTED';
        END IF;

    ELSE

        IF v_stop.actual_arrival_at IS NULL THEN
            RAISE EXCEPTION 'TRIP_STOP_ARRIVAL_REQUIRED';
        END IF;

        IF v_stop.actual_departure_at IS NOT NULL THEN
            RAISE EXCEPTION 'TRIP_STOP_ALREADY_DEPARTED';
        END IF;

        IF v_stop.sequence_number >= v_last_sequence THEN
            RAISE EXCEPTION 'FINAL_TRIP_STOP_CANNOT_BE_DEPARTED';
        END IF;

        IF EXISTS (
            SELECT 1
            FROM public.trip_stops previous_stop
            WHERE previous_stop.trip_id = p_trip_id
              AND previous_stop.sequence_number
                    < v_stop.sequence_number
              AND (
                  previous_stop.actual_arrival_at IS NULL
                  OR previous_stop.actual_departure_at IS NULL
              )
        ) THEN
            RAISE EXCEPTION 'PREVIOUS_TRIP_STOP_NOT_COMPLETED';
        END IF;

    END IF;
END;
$$;


-- =========================================================
-- 6. RECORD STOP ARRIVAL
-- =========================================================

CREATE OR REPLACE FUNCTION public.record_trip_stop_arrival(
    p_trip_id UUID,
    p_trip_stop_id UUID,
    p_user_id UUID,
    p_operation_key UUID,
    p_occurred_at TIMESTAMPTZ DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_trip RECORD;
    v_stop RECORD;
    v_existing RECORD;

    v_occurred_at TIMESTAMPTZ;
    v_event_id UUID;
BEGIN
    IF p_trip_id IS NULL
       OR p_trip_stop_id IS NULL
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'TRIP_STOP_ARRIVAL_PARAMETERS_REQUIRED';
    END IF;

    v_occurred_at := COALESCE(
        p_occurred_at,
        clock_timestamp()
    );

    IF v_occurred_at > clock_timestamp() THEN
        RAISE EXCEPTION 'TRIP_STOP_ARRIVAL_CANNOT_BE_IN_FUTURE';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    -- 1. Trip.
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
    FROM public.trip_stop_execution_events
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.trip_id IS DISTINCT FROM p_trip_id
           OR v_existing.trip_stop_id IS DISTINCT FROM p_trip_stop_id
           OR v_existing.action IS DISTINCT FROM 'arrival'
           OR v_existing.performed_by IS DISTINCT FROM p_user_id
           OR v_existing.occurred_at IS DISTINCT FROM v_occurred_at THEN
            RAISE EXCEPTION 'OPERATION_KEY_PAYLOAD_MISMATCH';
        END IF;

        RETURN v_existing.id;
    END IF;

    -- 2. Stop.
    SELECT *
    INTO v_stop
    FROM public.trip_stops
    WHERE id = p_trip_stop_id
      AND trip_id = p_trip_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_STOP_NOT_FOUND';
    END IF;

    IF NOT public.user_can_execute_trip_stop(
        p_user_id,
        p_trip_id
    ) THEN
        RAISE EXCEPTION 'TRIP_STOP_EXECUTION_PERMISSION_REQUIRED';
    END IF;

    PERFORM public.assert_trip_stop_execution_order(
        p_trip_id,
        p_trip_stop_id,
        'arrival'
    );

    IF v_occurred_at < v_trip.actual_departure_at THEN
        RAISE EXCEPTION 'TRIP_STOP_ARRIVAL_PRECEDES_TRIP_DEPARTURE';
    END IF;

    IF v_stop.planned_arrival_at IS NOT NULL
       AND v_occurred_at < v_trip.actual_departure_at THEN
        RAISE EXCEPTION 'INVALID_TRIP_STOP_ARRIVAL_TIME';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.trip_stop_execution_events
        WHERE trip_stop_id = p_trip_stop_id
          AND action = 'arrival'
    ) THEN
        RAISE EXCEPTION 'TRIP_STOP_ARRIVAL_ALREADY_RECORDED';
    END IF;

    UPDATE public.trip_stops
    SET
        actual_arrival_at = v_occurred_at,
        updated_at = NOW()
    WHERE id = p_trip_stop_id;

    INSERT INTO public.trip_stop_execution_events (
        trip_id,
        trip_stop_id,
        action,
        performed_by,
        operation_key,
        occurred_at
    )
    VALUES (
        p_trip_id,
        p_trip_stop_id,
        'arrival',
        p_user_id,
        p_operation_key,
        v_occurred_at
    )
    RETURNING id
    INTO v_event_id;

    INSERT INTO public.trip_events (
        trip_id,
        event_type,
        description,
        metadata,
        created_by
    )
    VALUES (
        p_trip_id,
        'stop_arrived',
        'Trip arrived at a route stop',
        jsonb_build_object(
            'trip_stop_id', p_trip_stop_id,
            'sequence_number', v_stop.sequence_number,
            'storage_point_id', v_stop.storage_point_id,
            'occurred_at', v_occurred_at,
            'execution_event_id', v_event_id
        ),
        p_user_id
    );

    RETURN v_event_id;
END;
$$;


-- =========================================================
-- 7. RECORD STOP DEPARTURE
-- =========================================================

CREATE OR REPLACE FUNCTION public.record_trip_stop_departure(
    p_trip_id UUID,
    p_trip_stop_id UUID,
    p_user_id UUID,
    p_operation_key UUID,
    p_occurred_at TIMESTAMPTZ DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_trip RECORD;
    v_stop RECORD;
    v_existing RECORD;

    v_occurred_at TIMESTAMPTZ;
    v_event_id UUID;
BEGIN
    IF p_trip_id IS NULL
       OR p_trip_stop_id IS NULL
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'TRIP_STOP_DEPARTURE_PARAMETERS_REQUIRED';
    END IF;

    v_occurred_at := COALESCE(
        p_occurred_at,
        clock_timestamp()
    );

    IF v_occurred_at > clock_timestamp() THEN
        RAISE EXCEPTION 'TRIP_STOP_DEPARTURE_CANNOT_BE_IN_FUTURE';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    -- 1. Trip.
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
    FROM public.trip_stop_execution_events
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.trip_id IS DISTINCT FROM p_trip_id
           OR v_existing.trip_stop_id IS DISTINCT FROM p_trip_stop_id
           OR v_existing.action IS DISTINCT FROM 'departure'
           OR v_existing.performed_by IS DISTINCT FROM p_user_id
           OR v_existing.occurred_at IS DISTINCT FROM v_occurred_at THEN
            RAISE EXCEPTION 'OPERATION_KEY_PAYLOAD_MISMATCH';
        END IF;

        RETURN v_existing.id;
    END IF;

    -- 2. Stop.
    SELECT *
    INTO v_stop
    FROM public.trip_stops
    WHERE id = p_trip_stop_id
      AND trip_id = p_trip_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_STOP_NOT_FOUND';
    END IF;

    IF NOT public.user_can_execute_trip_stop(
        p_user_id,
        p_trip_id
    ) THEN
        RAISE EXCEPTION 'TRIP_STOP_EXECUTION_PERMISSION_REQUIRED';
    END IF;

    PERFORM public.assert_trip_stop_execution_order(
        p_trip_id,
        p_trip_stop_id,
        'departure'
    );

    IF v_occurred_at < v_stop.actual_arrival_at THEN
        RAISE EXCEPTION 'TRIP_STOP_DEPARTURE_PRECEDES_ARRIVAL';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.trip_stop_execution_events
        WHERE trip_stop_id = p_trip_stop_id
          AND action = 'departure'
    ) THEN
        RAISE EXCEPTION 'TRIP_STOP_DEPARTURE_ALREADY_RECORDED';
    END IF;

    UPDATE public.trip_stops
    SET
        actual_departure_at = v_occurred_at,
        updated_at = NOW()
    WHERE id = p_trip_stop_id;

    INSERT INTO public.trip_stop_execution_events (
        trip_id,
        trip_stop_id,
        action,
        performed_by,
        operation_key,
        occurred_at
    )
    VALUES (
        p_trip_id,
        p_trip_stop_id,
        'departure',
        p_user_id,
        p_operation_key,
        v_occurred_at
    )
    RETURNING id
    INTO v_event_id;

    INSERT INTO public.trip_events (
        trip_id,
        event_type,
        description,
        metadata,
        created_by
    )
    VALUES (
        p_trip_id,
        'stop_departed',
        'Trip departed from a route stop',
        jsonb_build_object(
            'trip_stop_id', p_trip_stop_id,
            'sequence_number', v_stop.sequence_number,
            'storage_point_id', v_stop.storage_point_id,
            'occurred_at', v_occurred_at,
            'execution_event_id', v_event_id
        ),
        p_user_id
    );

    RETURN v_event_id;
END;
$$;


-- =========================================================
-- 8. READ-ONLY TRIP STOP EXECUTION VIEW
-- =========================================================

CREATE OR REPLACE VIEW public.v_trip_stop_execution AS
SELECT
    ts.id AS trip_stop_id,
    ts.trip_id,
    ts.sequence_number,
    ts.storage_point_id,
    ts.planned_arrival_at,
    ts.planned_departure_at,
    ts.actual_arrival_at,
    ts.actual_departure_at,

    arrival.performed_by AS arrival_confirmed_by,
    arrival.occurred_at AS arrival_confirmed_at,

    departure.performed_by AS departure_confirmed_by,
    departure.occurred_at AS departure_confirmed_at,

    CASE
        WHEN ts.actual_arrival_at IS NULL THEN 'pending'
        WHEN ts.actual_departure_at IS NULL
             AND ts.sequence_number = route.last_sequence
            THEN 'final_stop_arrived'
        WHEN ts.actual_departure_at IS NULL THEN 'at_stop'
        ELSE 'completed'
    END AS execution_status

FROM public.trip_stops ts

JOIN LATERAL (
    SELECT MAX(sequence_number) AS last_sequence
    FROM public.trip_stops
    WHERE trip_id = ts.trip_id
) route ON TRUE

LEFT JOIN public.trip_stop_execution_events arrival
    ON arrival.trip_stop_id = ts.id
   AND arrival.action = 'arrival'

LEFT JOIN public.trip_stop_execution_events departure
    ON departure.trip_stop_id = ts.id
   AND departure.action = 'departure';


-- =========================================================
-- 9. FUNCTION PRIVILEGES
-- =========================================================

REVOKE ALL ON FUNCTION
    public.record_trip_stop_arrival(UUID, UUID, UUID, UUID, TIMESTAMPTZ)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.record_trip_stop_departure(UUID, UUID, UUID, UUID, TIMESTAMPTZ)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.user_can_execute_trip_stop(UUID, UUID)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.assert_trip_stop_execution_order(UUID, UUID, TEXT)
FROM PUBLIC;


-- =========================================================
-- 10. DEPENDENCY VERIFICATION
-- =========================================================

DO $$
BEGIN
    IF to_regclass('public.trips') IS NULL
       OR to_regclass('public.trip_stops') IS NULL
       OR to_regclass('public.trip_events') IS NULL
       OR to_regclass('public.trip_stop_execution_events') IS NULL THEN
        RAISE EXCEPTION 'TRIP_STOP_EXECUTION_TABLE_MISSING';
    END IF;

    IF to_regprocedure(
        'public.record_trip_stop_arrival(uuid,uuid,uuid,uuid,timestamp with time zone)'
    ) IS NULL
       OR to_regprocedure(
        'public.record_trip_stop_departure(uuid,uuid,uuid,uuid,timestamp with time zone)'
    ) IS NULL
       OR to_regprocedure(
        'public.user_can_execute_trip_stop(uuid,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRIP_STOP_EXECUTION_FUNCTION_MISSING';
    END IF;
END;
$$;

COMMIT;
