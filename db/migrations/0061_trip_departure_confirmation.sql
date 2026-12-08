
BEGIN;

-- =========================================================
-- 1. DEPARTURE PERMISSION
-- =========================================================

INSERT INTO public.permissions (code, name)
VALUES (
    'trip_depart',
    'Authorize trip departure'
)
ON CONFLICT (code) DO NOTHING;


-- =========================================================
-- 2. DEPARTURE CONFIRMATION HISTORY
-- =========================================================

CREATE TABLE public.trip_departure_confirmations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    trip_id UUID NOT NULL UNIQUE
        REFERENCES public.trips(id) ON DELETE RESTRICT,

    route_version INTEGER NOT NULL
        CHECK (route_version > 0),

    departed_by UUID NOT NULL
        REFERENCES public.users(id) ON DELETE RESTRICT,

    operation_key UUID NOT NULL UNIQUE,

    departed_at TIMESTAMPTZ NOT NULL,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_trip_departure_route_version
        FOREIGN KEY (trip_id, route_version)
        REFERENCES public.trip_route_versions (
            trip_id,
            version_number
        )
        ON DELETE RESTRICT
);

CREATE INDEX idx_trip_departure_confirmations_departed_by
    ON public.trip_departure_confirmations (
        departed_by,
        departed_at DESC
    );


-- =========================================================
-- 3. IMMUTABLE DEPARTURE HISTORY
-- =========================================================

CREATE OR REPLACE FUNCTION public.prevent_trip_departure_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'TRIP_DEPARTURE_HISTORY_IS_IMMUTABLE';
END;
$$;

CREATE TRIGGER trg_trip_departure_confirmations_immutable
BEFORE UPDATE OR DELETE
ON public.trip_departure_confirmations
FOR EACH ROW
EXECUTE FUNCTION public.prevent_trip_departure_mutation();


-- =========================================================
-- 4. DEPARTURE AUTHORIZATION
--
-- A trip can be departed by:
-- - its assigned active driver;
-- - an active user with trip_depart permission.
-- =========================================================

CREATE OR REPLACE FUNCTION public.user_can_depart_trip(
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
              AND p.code = 'trip_depart'
        );
$$;


-- =========================================================
-- 5. ASSERT CURRENT ROUTE APPROVAL
--
-- Approval must belong to the current route version.
-- The current route must exactly match its snapshot.
-- =========================================================

CREATE OR REPLACE FUNCTION public.assert_trip_route_approved_for_departure(
    p_trip_id UUID,
    p_route_version INTEGER
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_approved_snapshot JSONB;
    v_current_snapshot JSONB;
BEGIN
    SELECT trv.route_snapshot
    INTO v_approved_snapshot
    FROM public.trip_route_versions trv
    WHERE trv.trip_id = p_trip_id
      AND trv.version_number = p_route_version;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'CURRENT_TRIP_ROUTE_VERSION_NOT_FOUND';
    END IF;

    v_current_snapshot :=
        public.get_trip_route_snapshot(p_trip_id);

    IF v_current_snapshot IS DISTINCT FROM v_approved_snapshot THEN
        RAISE EXCEPTION 'TRIP_ROUTE_VERSION_OUTDATED';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.trip_route_approvals tra
        WHERE tra.trip_id = p_trip_id
          AND tra.route_version = p_route_version
    ) THEN
        RAISE EXCEPTION 'TRIP_ROUTE_VERSION_NOT_APPROVED';
    END IF;
END;
$$;


-- =========================================================
-- 6. CONTROLLED TRIP DEPARTURE
--
-- This function is the only supported application workflow
-- for confirming the departure of a ready trip.
--
-- It revalidates:
-- - trip state;
-- - actor authorization;
-- - driver and vehicle;
-- - route and route approval;
-- - assigned shipments;
-- - route capacity.
-- =========================================================

CREATE OR REPLACE FUNCTION public.depart_trip(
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

    v_departure_id UUID;
    v_departed_at TIMESTAMPTZ;
BEGIN
    IF p_trip_id IS NULL
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'TRIP_DEPARTURE_PARAMETERS_REQUIRED';
    END IF;

    -- Serialize retries using the operation key.
    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    -- Lock the trip before validating its state.
    SELECT *
    INTO v_trip
    FROM public.trips
    WHERE id = p_trip_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_NOT_FOUND';
    END IF;

    -- Idempotency check.
    SELECT *
    INTO v_existing
    FROM public.trip_departure_confirmations
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.trip_id IS DISTINCT FROM p_trip_id
           OR v_existing.departed_by IS DISTINCT FROM p_user_id THEN
            RAISE EXCEPTION 'OPERATION_KEY_PAYLOAD_MISMATCH';
        END IF;

        RETURN v_existing.id;
    END IF;

    -- Reject a second departure attempt with a different key.
    IF EXISTS (
        SELECT 1
        FROM public.trip_departure_confirmations
        WHERE trip_id = p_trip_id
    ) THEN
        RAISE EXCEPTION 'TRIP_DEPARTURE_ALREADY_CONFIRMED';
    END IF;

    IF v_trip.status <> 'ready' THEN
        RAISE EXCEPTION 'TRIP_MUST_BE_READY_FOR_DEPARTURE';
    END IF;

    IF v_trip.actual_departure_at IS NOT NULL THEN
        RAISE EXCEPTION 'TRIP_ALREADY_HAS_DEPARTURE_TIMESTAMP';
    END IF;

    -- Validate the actor.
    IF NOT public.user_can_depart_trip(
        p_user_id,
        p_trip_id
    ) THEN
        RAISE EXCEPTION 'TRIP_DEPARTURE_PERMISSION_REQUIRED';
    END IF;

    -- Validate the current route version and approval.
    PERFORM public.assert_trip_route_approved_for_departure(
        p_trip_id,
        v_trip.route_version
    );

    -- Revalidate driver, vehicle and their authorizations.
    PERFORM public.validate_trip_driver_and_vehicle(
        p_trip_id
    );

    -- Revalidate shipment assignment and route order.
    PERFORM public.validate_trip_shipment_routes(
        p_trip_id
    );

    -- Revalidate capacity on every route leg.
    PERFORM public.validate_trip_leg_capacity(
        p_trip_id
    );

    -- A departure cannot be confirmed after stop activity
    -- has already been recorded.
    IF EXISTS (
        SELECT 1
        FROM public.trip_stops
        WHERE trip_id = p_trip_id
          AND (
              actual_arrival_at IS NOT NULL
              OR actual_departure_at IS NOT NULL
          )
    ) THEN
        RAISE EXCEPTION 'TRIP_HAS_STOP_ACTIVITY_BEFORE_DEPARTURE';
    END IF;

    v_departed_at := clock_timestamp();

    -- Update trip state. Existing status transition and
    -- departure timestamp constraints remain enforced.
    UPDATE public.trips
    SET
        status = 'in_transit',
        actual_departure_at = v_departed_at,
        updated_by = p_user_id,
        updated_at = v_departed_at
    WHERE id = p_trip_id;

    -- Store immutable departure confirmation.
    INSERT INTO public.trip_departure_confirmations (
        trip_id,
        route_version,
        departed_by,
        operation_key,
        departed_at
    )
    VALUES (
        p_trip_id,
        v_trip.route_version,
        p_user_id,
        p_operation_key,
        v_departed_at
    )
    RETURNING id
    INTO v_departure_id;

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
        'departed',
        'ready',
        'in_transit',
        'Trip departure confirmed',
        jsonb_build_object(
            'route_version', v_trip.route_version,
            'departure_confirmation_id', v_departure_id,
            'departed_at', v_departed_at
        ),
        p_user_id
    );

    RETURN v_departure_id;
END;
$$;


-- =========================================================
-- 7. FUNCTION PRIVILEGES
-- =========================================================

REVOKE ALL ON FUNCTION
    public.depart_trip(UUID, UUID, UUID)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.user_can_depart_trip(UUID, UUID)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.assert_trip_route_approved_for_departure(UUID, INTEGER)
FROM PUBLIC;


-- =========================================================
-- 8. DEPENDENCY VERIFICATION
-- =========================================================

DO $$
BEGIN
    IF to_regclass(
        'public.trips'
    ) IS NULL
    OR to_regclass(
        'public.trip_stops'
    ) IS NULL
    OR to_regclass(
        'public.trip_route_versions'
    ) IS NULL
    OR to_regclass(
        'public.trip_route_approvals'
    ) IS NULL
    OR to_regclass(
        'public.trip_departure_confirmations'
    ) IS NULL
    OR to_regclass(
        'public.trip_events'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRIP_DEPARTURE_DEPENDENCY_TABLE_MISSING';
    END IF;

    IF to_regprocedure(
        'public.validate_trip_driver_and_vehicle(uuid)'
    ) IS NULL
    OR to_regprocedure(
        'public.validate_trip_shipment_routes(uuid)'
    ) IS NULL
    OR to_regprocedure(
        'public.validate_trip_leg_capacity(uuid)'
    ) IS NULL
    OR to_regprocedure(
        'public.get_trip_route_snapshot(uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRIP_DEPARTURE_DEPENDENCY_FUNCTION_MISSING';
    END IF;
END;
$$;

COMMIT;
