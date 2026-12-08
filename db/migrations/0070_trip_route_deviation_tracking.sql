BEGIN;


-- =========================================================
-- 1. PERMISSION
-- =========================================================

INSERT INTO permissions (code, name)
VALUES (
    'trip_route_deviation_manage',
    'Manage trip route deviations'
)
ON CONFLICT (code) DO NOTHING;


CREATE OR REPLACE FUNCTION user_can_manage_trip_route_deviation(
    p_user_id UUID
)
RETURNS BOOLEAN
LANGUAGE SQL
STABLE
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM users u
        JOIN user_roles ur
            ON ur.user_id = u.id
        JOIN role_permissions rp
            ON rp.role_id = ur.role_id
        JOIN permissions p
            ON p.id = rp.permission_id
        WHERE u.id = p_user_id
          AND u.is_active = TRUE
          AND u.deleted_at IS NULL
          AND p.code = 'trip_route_deviation_manage'
    );
$$;


-- =========================================================
-- 2. DEVIATION CLOSURE ACTOR
-- =========================================================

ALTER TABLE trip_route_deviations
    ADD COLUMN ended_by UUID
        REFERENCES users(id) ON DELETE RESTRICT;


-- Existing closed deviations have no recorded closing actor.
-- Preserve their historical timestamps and use their
-- original reporter as the legacy actor reference.
UPDATE trip_route_deviations
SET ended_by = reported_by
WHERE ended_at IS NOT NULL
  AND ended_by IS NULL;


ALTER TABLE trip_route_deviations
    ADD CONSTRAINT chk_trip_route_deviation_closure_actor
    CHECK (
        (ended_at IS NULL AND ended_by IS NULL)
        OR
        (ended_at IS NOT NULL AND ended_by IS NOT NULL)
    );


-- =========================================================
-- 3. ONLY ONE ACTIVE DEVIATION PER TRIP
-- =========================================================

CREATE UNIQUE INDEX uq_trip_route_deviations_one_active
    ON trip_route_deviations(trip_id)
    WHERE ended_at IS NULL;


-- =========================================================
-- 4. IMMUTABLE DEVIATION EVENT HISTORY
-- =========================================================

CREATE TABLE trip_route_deviation_events (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    deviation_id UUID NOT NULL,

    trip_id UUID NOT NULL,

    event_type TEXT NOT NULL
        CHECK (
            event_type IN (
                'started',
                'ended'
            )
        ),

    actor_id UUID NOT NULL
        REFERENCES users(id) ON DELETE RESTRICT,

    occurred_at TIMESTAMPTZ NOT NULL,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_route_deviation_event
        FOREIGN KEY (deviation_id, trip_id)
        REFERENCES trip_route_deviations(id, trip_id)
        ON DELETE RESTRICT,

    CONSTRAINT uq_route_deviation_event_type
        UNIQUE (deviation_id, event_type)
);


CREATE INDEX idx_trip_route_deviation_events_trip
    ON trip_route_deviation_events(
        trip_id,
        occurred_at
    );


CREATE OR REPLACE FUNCTION prevent_trip_route_deviation_event_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'ROUTE_DEVIATION_EVENT_HISTORY_IS_IMMUTABLE';
END;
$$;


CREATE TRIGGER trg_trip_route_deviation_events_immutable
BEFORE UPDATE OR DELETE
ON trip_route_deviation_events
FOR EACH ROW
EXECUTE FUNCTION
    prevent_trip_route_deviation_event_mutation();


-- =========================================================
-- 5. BACKFILL EXISTING DEVIATION EVENTS
-- =========================================================

INSERT INTO trip_route_deviation_events (
    deviation_id,
    trip_id,
    event_type,
    actor_id,
    occurred_at
)
SELECT
    deviation.id,
    deviation.trip_id,
    'started',
    deviation.reported_by,
    deviation.started_at
FROM trip_route_deviations deviation
ON CONFLICT (deviation_id, event_type) DO NOTHING;


INSERT INTO trip_route_deviation_events (
    deviation_id,
    trip_id,
    event_type,
    actor_id,
    occurred_at
)
SELECT
    deviation.id,
    deviation.trip_id,
    'ended',
    deviation.ended_by,
    deviation.ended_at
FROM trip_route_deviations deviation
WHERE deviation.ended_at IS NOT NULL
  AND deviation.ended_by IS NOT NULL
ON CONFLICT (deviation_id, event_type) DO NOTHING;


-- =========================================================
-- 6. RECORD DEVIATION EVENTS AUTOMATICALLY
-- =========================================================

CREATE OR REPLACE FUNCTION record_trip_route_deviation_event()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN

        INSERT INTO trip_route_deviation_events (
            deviation_id,
            trip_id,
            event_type,
            actor_id,
            occurred_at
        )
        VALUES (
            NEW.id,
            NEW.trip_id,
            'started',
            NEW.reported_by,
            NEW.started_at
        );

        RETURN NEW;
    END IF;


    IF TG_OP = 'UPDATE'
       AND OLD.ended_at IS NULL
       AND NEW.ended_at IS NOT NULL THEN

        INSERT INTO trip_route_deviation_events (
            deviation_id,
            trip_id,
            event_type,
            actor_id,
            occurred_at
        )
        VALUES (
            NEW.id,
            NEW.trip_id,
            'ended',
            NEW.ended_by,
            NEW.ended_at
        );

        RETURN NEW;
    END IF;

    RETURN NEW;
END;
$$;


CREATE TRIGGER trg_trip_route_deviation_event_insert
AFTER INSERT
ON trip_route_deviations
FOR EACH ROW
EXECUTE FUNCTION record_trip_route_deviation_event();


CREATE TRIGGER trg_trip_route_deviation_event_close
AFTER UPDATE OF ended_at
ON trip_route_deviations
FOR EACH ROW
WHEN (
    OLD.ended_at IS NULL
    AND NEW.ended_at IS NOT NULL
)
EXECUTE FUNCTION record_trip_route_deviation_event();


-- =========================================================
-- 7. STRICT DEVIATION UPDATE VALIDATION
-- =========================================================

CREATE OR REPLACE FUNCTION validate_trip_route_deviation_update()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.trip_id IS DISTINCT FROM OLD.trip_id
       OR NEW.reported_by IS DISTINCT FROM OLD.reported_by
       OR NEW.reason IS DISTINCT FROM OLD.reason
       OR NEW.description IS DISTINCT FROM OLD.description
       OR NEW.started_at IS DISTINCT FROM OLD.started_at
       OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN

        RAISE EXCEPTION 'ROUTE_DEVIATION_DETAILS_ARE_IMMUTABLE';
    END IF;


    IF OLD.ended_at IS NOT NULL THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_ALREADY_CLOSED';
    END IF;


    IF NEW.ended_at IS NULL
       OR NEW.ended_by IS NULL THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_CLOSURE_FIELDS_REQUIRED';
    END IF;


    IF NEW.ended_at < OLD.started_at THEN
        RAISE EXCEPTION 'INVALID_ROUTE_DEVIATION_END_TIME';
    END IF;


    IF NOT EXISTS (
        SELECT 1
        FROM users
        WHERE id = NEW.ended_by
          AND is_active = TRUE
          AND deleted_at IS NULL
    ) THEN
        RAISE EXCEPTION 'ACTIVE_USER_REQUIRED';
    END IF;


    RETURN NEW;
END;
$$;


-- =========================================================
-- 8. START ROUTE DEVIATION
-- =========================================================

CREATE OR REPLACE FUNCTION start_trip_route_deviation(
    p_trip_id UUID,
    p_user_id UUID,
    p_reason TEXT,
    p_description TEXT DEFAULT NULL,
    p_started_at TIMESTAMPTZ DEFAULT NOW()
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_deviation_id UUID;
    v_trip RECORD;
BEGIN
    IF p_trip_id IS NULL
       OR p_user_id IS NULL THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_ARGUMENTS_REQUIRED';
    END IF;


    IF NULLIF(BTRIM(p_reason), '') IS NULL
       OR LENGTH(BTRIM(p_reason)) > 500 THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_REASON_REQUIRED';
    END IF;


    IF p_description IS NOT NULL
       AND LENGTH(p_description) > 2000 THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_DESCRIPTION_TOO_LONG';
    END IF;


    IF p_started_at IS NULL
       OR p_started_at > NOW() THEN
        RAISE EXCEPTION 'INVALID_ROUTE_DEVIATION_START_TIME';
    END IF;


    IF NOT user_can_manage_trip_route_deviation(p_user_id) THEN
        RAISE EXCEPTION 'PERMISSION_DENIED';
    END IF;


    -- Lock order: trip -> deviation.
    SELECT
        id,
        status,
        actual_departure_at
    INTO v_trip
    FROM trips
    WHERE id = p_trip_id
    FOR UPDATE;


    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_NOT_FOUND';
    END IF;


    IF v_trip.status <> 'in_transit'
       OR v_trip.actual_departure_at IS NULL THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_REQUIRES_IN_TRANSIT_TRIP';
    END IF;


    IF p_started_at < v_trip.actual_departure_at THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_PRECEDES_TRIP_DEPARTURE';
    END IF;


    IF EXISTS (
        SELECT 1
        FROM trip_route_deviations
        WHERE trip_id = p_trip_id
          AND ended_at IS NULL
    ) THEN
        RAISE EXCEPTION 'ACTIVE_ROUTE_DEVIATION_ALREADY_EXISTS';
    END IF;


    INSERT INTO trip_route_deviations (
        trip_id,
        reported_by,
        reason,
        description,
        started_at
    )
    VALUES (
        p_trip_id,
        p_user_id,
        BTRIM(p_reason),
        NULLIF(BTRIM(p_description), ''),
        p_started_at
    )
    RETURNING id
    INTO v_deviation_id;


    RETURN v_deviation_id;
END;
$$;


-- =========================================================
-- 9. END ROUTE DEVIATION
-- =========================================================

CREATE OR REPLACE FUNCTION end_trip_route_deviation(
    p_deviation_id UUID,
    p_user_id UUID,
    p_ended_at TIMESTAMPTZ DEFAULT NOW()
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_deviation RECORD;
    v_trip RECORD;
BEGIN
    IF p_deviation_id IS NULL
       OR p_user_id IS NULL THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_ARGUMENTS_REQUIRED';
    END IF;


    IF p_ended_at IS NULL
       OR p_ended_at > NOW() THEN
        RAISE EXCEPTION 'INVALID_ROUTE_DEVIATION_END_TIME';
    END IF;


    IF NOT user_can_manage_trip_route_deviation(p_user_id) THEN
        RAISE EXCEPTION 'PERMISSION_DENIED';
    END IF;


    -- Resolve trip ID before acquiring locks.
    SELECT trip_id
    INTO v_deviation
    FROM trip_route_deviations
    WHERE id = p_deviation_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_NOT_FOUND';
    END IF;


    -- Lock order: trip -> deviation.
    SELECT id, status
    INTO v_trip
    FROM trips
    WHERE id = v_deviation.trip_id
    FOR UPDATE;


    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_NOT_FOUND';
    END IF;


    SELECT *
    INTO v_deviation
    FROM trip_route_deviations
    WHERE id = p_deviation_id
      AND trip_id = v_trip.id
    FOR UPDATE;


    IF NOT FOUND THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_NOT_FOUND';
    END IF;


    IF v_deviation.ended_at IS NOT NULL THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_ALREADY_CLOSED';
    END IF;


    IF p_ended_at < v_deviation.started_at THEN
        RAISE EXCEPTION 'INVALID_ROUTE_DEVIATION_END_TIME';
    END IF;


    UPDATE trip_route_deviations
    SET
        ended_at = p_ended_at,
        ended_by = p_user_id
    WHERE id = p_deviation_id;


    RETURN p_deviation_id;
END;
$$;


-- =========================================================
-- 10. ROUTE DEVIATION LIFECYCLE VIEW
-- =========================================================

CREATE OR REPLACE VIEW v_trip_route_deviation_lifecycle AS
SELECT
    deviation.id AS deviation_id,

    deviation.trip_id,
    trip.trip_number,
    trip.status AS trip_status,

    deviation.reason,
    deviation.description,

    deviation.reported_by,
    deviation.started_at,

    deviation.ended_by,
    deviation.ended_at,

    CASE
        WHEN deviation.ended_at IS NULL THEN 'active'
        ELSE 'ended'
    END AS deviation_status,

    COUNT(segment.id)::INTEGER AS actual_segment_count,

    COUNT(segment.id) FILTER (
        WHERE segment.ended_at IS NULL
    )::INTEGER AS open_segment_count

FROM trip_route_deviations deviation

JOIN trips trip
    ON trip.id = deviation.trip_id

LEFT JOIN trip_actual_route_segments segment
    ON segment.deviation_id = deviation.id

GROUP BY
    deviation.id,
    trip.id,
    trip.trip_number,
    trip.status;


-- =========================================================
-- 11. PRIVILEGES
-- =========================================================

REVOKE ALL ON FUNCTION
    user_can_manage_trip_route_deviation(UUID)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    prevent_trip_route_deviation_event_mutation()
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    record_trip_route_deviation_event()
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    start_trip_route_deviation(
        UUID,
        UUID,
        TEXT,
        TEXT,
        TIMESTAMPTZ
    )
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    end_trip_route_deviation(
        UUID,
        UUID,
        TIMESTAMPTZ
    )
FROM PUBLIC;


-- =========================================================
-- 12. REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regclass(
        'public.trip_route_deviations'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRIP_ROUTE_DEVIATIONS_TABLE_MISSING';
    END IF;

    IF to_regclass(
        'public.trip_actual_route_segments'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRIP_ACTUAL_ROUTE_SEGMENTS_TABLE_MISSING';
    END IF;

    IF to_regclass(
        'public.trip_route_deviation_events'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRIP_ROUTE_DEVIATION_EVENTS_TABLE_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_route_deviation_lifecycle'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRIP_ROUTE_DEVIATION_LIFECYCLE_VIEW_MISSING';
    END IF;
END;
$$;


COMMIT;
