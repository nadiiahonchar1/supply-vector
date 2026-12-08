
BEGIN;

-- =========================================================
-- 1. ROUTE REVISION PERMISSION
-- =========================================================

INSERT INTO permissions (code, name)
VALUES (
    'trip_route_revise',
    'Revise trip route'
)
ON CONFLICT (code) DO NOTHING;


-- =========================================================
-- 2. ROUTE DEVIATIONS
-- =========================================================

CREATE TABLE trip_route_deviations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    trip_id UUID NOT NULL
        REFERENCES trips(id) ON DELETE RESTRICT,

    reported_by UUID NOT NULL
        REFERENCES users(id) ON DELETE RESTRICT,

    reason TEXT NOT NULL
        CHECK (LENGTH(BTRIM(reason)) BETWEEN 1 AND 500),

    description TEXT
        CHECK (
            description IS NULL
            OR LENGTH(description) <= 2000
        ),

    started_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    ended_at TIMESTAMPTZ,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT trip_route_deviations_time_check
        CHECK (
            ended_at IS NULL
            OR ended_at >= started_at
        ),

    CONSTRAINT trip_route_deviations_id_trip_unique
        UNIQUE (id, trip_id)
);

CREATE INDEX idx_trip_route_deviations_trip
    ON trip_route_deviations(trip_id, started_at DESC);


-- =========================================================
-- 3. ACTUAL ROUTE SEGMENTS
-- =========================================================

CREATE TABLE trip_actual_route_segments (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    trip_id UUID NOT NULL
        REFERENCES trips(id) ON DELETE RESTRICT,

    deviation_id UUID,

    sequence INTEGER NOT NULL
        CHECK (sequence > 0),

    started_at TIMESTAMPTZ NOT NULL,

    ended_at TIMESTAMPTZ,

    start_latitude NUMERIC(9, 6),
    start_longitude NUMERIC(9, 6),

    end_latitude NUMERIC(9, 6),
    end_longitude NUMERIC(9, 6),

    description TEXT
        CHECK (
            description IS NULL
            OR LENGTH(description) <= 2000
        ),

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT actual_route_segment_time_check
        CHECK (
            ended_at IS NULL
            OR ended_at >= started_at
        ),

    CONSTRAINT actual_route_start_coordinates_check
        CHECK (
            (
                start_latitude IS NULL
                AND start_longitude IS NULL
            )
            OR (
                start_latitude BETWEEN -90 AND 90
                AND start_longitude BETWEEN -180 AND 180
            )
        ),

    CONSTRAINT actual_route_end_coordinates_check
        CHECK (
            (
                end_latitude IS NULL
                AND end_longitude IS NULL
            )
            OR (
                end_latitude BETWEEN -90 AND 90
                AND end_longitude BETWEEN -180 AND 180
            )
        ),

    CONSTRAINT actual_route_segment_deviation_fk
        FOREIGN KEY (deviation_id, trip_id)
        REFERENCES trip_route_deviations(id, trip_id)
        ON DELETE RESTRICT,

    CONSTRAINT actual_route_segment_sequence_unique
        UNIQUE (trip_id, sequence)
);

CREATE INDEX idx_actual_route_segments_trip
    ON trip_actual_route_segments(trip_id, sequence);


-- =========================================================
-- 4. ROUTE REVISION HISTORY
-- =========================================================

CREATE TABLE trip_route_revision_events (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    trip_id UUID NOT NULL
        REFERENCES trips(id) ON DELETE RESTRICT,

    previous_version INTEGER NOT NULL
        CHECK (previous_version > 0),

    new_version INTEGER NOT NULL
        CHECK (new_version > previous_version),

    reason TEXT NOT NULL
        CHECK (LENGTH(BTRIM(reason)) BETWEEN 1 AND 2000),

    changed_by UUID NOT NULL
        REFERENCES users(id) ON DELETE RESTRICT,

    operation_key UUID NOT NULL UNIQUE,

    previous_route_snapshot JSONB NOT NULL
        CHECK (
            JSONB_TYPEOF(previous_route_snapshot) = 'array'
        ),

    new_route_snapshot JSONB NOT NULL
        CHECK (
            JSONB_TYPEOF(new_route_snapshot) = 'array'
        ),

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_trip_route_revision_events_trip
    ON trip_route_revision_events(trip_id, created_at DESC);


-- =========================================================
-- 5. IMMUTABLE ROUTE REVISION HISTORY
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_trip_route_revision_event_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'TRIP_ROUTE_REVISION_HISTORY_IS_IMMUTABLE';
END;
$$;

CREATE TRIGGER trg_trip_route_revision_events_immutable
BEFORE UPDATE OR DELETE
ON trip_route_revision_events
FOR EACH ROW
EXECUTE FUNCTION prevent_trip_route_revision_event_mutation();


-- =========================================================
-- 6. PROTECT COMPLETED TRIP STOPS
-- =========================================================

CREATE OR REPLACE FUNCTION protect_completed_trip_stops()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF OLD.actual_arrival_at IS NOT NULL
           OR OLD.actual_departure_at IS NOT NULL THEN
            RAISE EXCEPTION 'COMPLETED_TRIP_STOP_CANNOT_BE_DELETED';
        END IF;

        RETURN OLD;
    END IF;

    IF TG_OP = 'UPDATE' THEN

        IF OLD.actual_arrival_at IS NOT NULL
           AND NEW.actual_arrival_at
               IS DISTINCT FROM OLD.actual_arrival_at THEN
            RAISE EXCEPTION 'ACTUAL_ARRIVAL_TIMESTAMP_IS_IMMUTABLE';
        END IF;

        IF OLD.actual_departure_at IS NOT NULL
           AND NEW.actual_departure_at
               IS DISTINCT FROM OLD.actual_departure_at THEN
            RAISE EXCEPTION 'ACTUAL_DEPARTURE_TIMESTAMP_IS_IMMUTABLE';
        END IF;

        IF OLD.actual_arrival_at IS NOT NULL
           OR OLD.actual_departure_at IS NOT NULL THEN

            IF NEW.trip_id IS DISTINCT FROM OLD.trip_id
               OR NEW.sequence_number
                    IS DISTINCT FROM OLD.sequence_number
               OR NEW.storage_point_id
                    IS DISTINCT FROM OLD.storage_point_id
               OR NEW.planned_arrival_at
                    IS DISTINCT FROM OLD.planned_arrival_at
               OR NEW.planned_departure_at
                    IS DISTINCT FROM OLD.planned_departure_at THEN

                RAISE EXCEPTION
                    'COMPLETED_TRIP_STOP_ROUTE_DATA_IS_IMMUTABLE';
            END IF;
        END IF;

        RETURN NEW;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_trip_completed_stop_guard
BEFORE UPDATE OR DELETE
ON trip_stops
FOR EACH ROW
EXECUTE FUNCTION protect_completed_trip_stops();


-- =========================================================
-- 7. ROUTE SNAPSHOT VALIDATION
-- =========================================================

CREATE OR REPLACE FUNCTION validate_completed_stops_preserved(
    p_trip_id UUID,
    p_new_snapshot JSONB
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_stop RECORD;
    v_snapshot_stop JSONB;
BEGIN
    IF p_new_snapshot IS NULL
       OR JSONB_TYPEOF(p_new_snapshot) <> 'array' THEN
        RAISE EXCEPTION 'INVALID_ROUTE_SNAPSHOT';
    END IF;

    FOR v_stop IN
        SELECT
            id,
            sequence_number,
            storage_point_id
        FROM trip_stops
        WHERE trip_id = p_trip_id
          AND (
              actual_arrival_at IS NOT NULL
              OR actual_departure_at IS NOT NULL
          )
        ORDER BY sequence_number
    LOOP

        SELECT element
        INTO v_snapshot_stop
        FROM JSONB_ARRAY_ELEMENTS(p_new_snapshot) AS element
        WHERE element->>'stop_id' = v_stop.id::TEXT;

        IF v_snapshot_stop IS NULL THEN
            RAISE EXCEPTION
                'COMPLETED_TRIP_STOP_MISSING_FROM_NEW_ROUTE';
        END IF;

        IF (v_snapshot_stop->>'sequence_number')::INTEGER
             IS DISTINCT FROM v_stop.sequence_number
           OR (v_snapshot_stop->>'storage_point_id')::UUID
             IS DISTINCT FROM v_stop.storage_point_id THEN

            RAISE EXCEPTION
                'COMPLETED_TRIP_STOP_CHANGED_IN_NEW_ROUTE';
        END IF;

    END LOOP;
END;
$$;


-- =========================================================
-- 8. ROUTE REVISION ELIGIBILITY
-- =========================================================

CREATE OR REPLACE FUNCTION assert_trip_route_can_be_revised(
    p_trip_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_trip RECORD;
BEGIN
    SELECT
        status,
        actual_departure_at
    INTO v_trip
    FROM trips
    WHERE id = p_trip_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_NOT_FOUND';
    END IF;

    IF v_trip.status IN ('planned', 'ready') THEN

        IF v_trip.actual_departure_at IS NOT NULL THEN
            RAISE EXCEPTION 'TRIP_DEPARTURE_ALREADY_RECORDED';
        END IF;

        RETURN;
    END IF;

    IF v_trip.status = 'in_transit' THEN

        IF v_trip.actual_departure_at IS NULL THEN
            RAISE EXCEPTION 'TRIP_DEPARTURE_NOT_RECORDED';
        END IF;

        RETURN;
    END IF;

    RAISE EXCEPTION 'TRIP_ROUTE_CANNOT_BE_REVISED_IN_CURRENT_STATUS';
END;
$$;


-- =========================================================
-- 9. ROUTE REVISION PERMISSION CHECK
-- =========================================================

CREATE OR REPLACE FUNCTION user_can_revise_trip_route(
    p_user_id UUID
)
RETURNS BOOLEAN
LANGUAGE sql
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
          AND p.code = 'trip_route_revise'
    );
$$;


-- =========================================================
-- 10. ATOMIC ROUTE REVISION
--
-- p_stops format:
-- [
--   {
--     "stop_id": "existing UUID or null",
--     "sequence_number": 1,
--     "storage_point_id": "UUID",
--     "planned_arrival_at": null,
--     "planned_departure_at": null
--   }
-- ]
--
-- Completed stops must retain their ID, sequence and
-- storage point. Uncompleted stops can be changed.
-- =========================================================

CREATE OR REPLACE FUNCTION revise_trip_route(
    p_trip_id UUID,
    p_user_id UUID,
    p_reason TEXT,
    p_operation_key UUID,
    p_stops JSONB
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_trip RECORD;
    v_existing RECORD;
    v_stop JSONB;
    v_stop_id UUID;
    v_storage_point_id UUID;
    v_sequence_number INTEGER;
    v_arrival_at TIMESTAMPTZ;
    v_departure_at TIMESTAMPTZ;

    v_stop_count INTEGER;
    v_distinct_sequences INTEGER;
    v_min_sequence INTEGER;
    v_max_sequence INTEGER;

    v_offset INTEGER;
    v_new_version INTEGER;

    v_previous_snapshot JSONB;
    v_new_snapshot JSONB;

    v_event_id UUID;
BEGIN
    -- -----------------------------------------------------
    -- Basic validation
    -- -----------------------------------------------------

    IF p_trip_id IS NULL
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'ROUTE_REVISION_PARAMETERS_REQUIRED';
    END IF;

    IF NULLIF(BTRIM(p_reason), '') IS NULL
       OR LENGTH(BTRIM(p_reason)) > 2000 THEN
        RAISE EXCEPTION 'ROUTE_REVISION_REASON_REQUIRED';
    END IF;

    IF p_stops IS NULL
       OR JSONB_TYPEOF(p_stops) <> 'array'
       OR JSONB_ARRAY_LENGTH(p_stops) < 2 THEN
        RAISE EXCEPTION 'ROUTE_REQUIRES_AT_LEAST_TWO_STOPS';
    END IF;

    IF NOT user_can_revise_trip_route(p_user_id) THEN
        RAISE EXCEPTION 'PERMISSION_DENIED';
    END IF;


    -- -----------------------------------------------------
    -- Lock trip first
    -- -----------------------------------------------------

    SELECT *
    INTO v_trip
    FROM trips
    WHERE id = p_trip_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_NOT_FOUND';
    END IF;


    -- -----------------------------------------------------
    -- Idempotency
    -- -----------------------------------------------------

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    SELECT *
    INTO v_existing
    FROM trip_route_revision_events
    WHERE operation_key = p_operation_key;

    IF FOUND THEN

        IF v_existing.trip_id IS DISTINCT FROM p_trip_id
           OR v_existing.changed_by IS DISTINCT FROM p_user_id
           OR v_existing.reason IS DISTINCT FROM BTRIM(p_reason) THEN
            RAISE EXCEPTION 'OPERATION_KEY_PAYLOAD_MISMATCH';
        END IF;

        RETURN v_existing.id;
    END IF;


    -- -----------------------------------------------------
    -- Validate trip state
    -- -----------------------------------------------------

    PERFORM assert_trip_route_can_be_revised(p_trip_id);

    IF v_trip.route_version IS NULL
       OR v_trip.route_version <= 0 THEN
        RAISE EXCEPTION 'INVALID_CURRENT_ROUTE_VERSION';
    END IF;

    v_previous_snapshot :=
        get_trip_route_snapshot(p_trip_id);

    IF JSONB_ARRAY_LENGTH(v_previous_snapshot) < 2 THEN
        RAISE EXCEPTION 'CURRENT_TRIP_ROUTE_IS_INVALID';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM trip_route_versions
        WHERE trip_id = p_trip_id
          AND version_number = v_trip.route_version
    ) THEN
        RAISE EXCEPTION 'CURRENT_ROUTE_VERSION_NOT_FOUND';
    END IF;


    -- -----------------------------------------------------
    -- Validate requested sequence numbers
    -- -----------------------------------------------------

    SELECT
        COUNT(*),
        COUNT(DISTINCT (element->>'sequence_number')::INTEGER),
        MIN((element->>'sequence_number')::INTEGER),
        MAX((element->>'sequence_number')::INTEGER)
    INTO
        v_stop_count,
        v_distinct_sequences,
        v_min_sequence,
        v_max_sequence
    FROM JSONB_ARRAY_ELEMENTS(p_stops) AS element;

    IF v_stop_count < 2
       OR v_distinct_sequences <> v_stop_count
       OR v_min_sequence <> 1
       OR v_max_sequence <> v_stop_count THEN
        RAISE EXCEPTION 'ROUTE_SEQUENCE_MUST_BE_CONTIGUOUS';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM JSONB_ARRAY_ELEMENTS(p_stops) AS element
        WHERE element->>'storage_point_id' IS NULL
           OR element->>'sequence_number' IS NULL
    ) THEN
        RAISE EXCEPTION 'ROUTE_STOP_FIELDS_REQUIRED';
    END IF;

    IF (
        SELECT COUNT(DISTINCT element->>'stop_id')
        FROM JSONB_ARRAY_ELEMENTS(p_stops) AS element
        WHERE element->>'stop_id' IS NOT NULL
    ) <> (
        SELECT COUNT(*)
        FROM JSONB_ARRAY_ELEMENTS(p_stops) AS element
        WHERE element->>'stop_id' IS NOT NULL
    ) THEN
        RAISE EXCEPTION 'DUPLICATE_ROUTE_STOP_ID';
    END IF;


    -- -----------------------------------------------------
    -- Preserve all completed stops
    -- -----------------------------------------------------

    PERFORM validate_completed_stops_preserved(
        p_trip_id,
        p_stops
    );


    -- -----------------------------------------------------
    -- Validate referenced existing stops
    -- -----------------------------------------------------

    FOR v_stop IN
        SELECT element
        FROM JSONB_ARRAY_ELEMENTS(p_stops) AS element
    LOOP

        IF v_stop->>'stop_id' IS NOT NULL THEN

            v_stop_id := (v_stop->>'stop_id')::UUID;

            IF NOT EXISTS (
                SELECT 1
                FROM trip_stops ts
                WHERE ts.id = v_stop_id
                  AND ts.trip_id = p_trip_id
            ) THEN
                RAISE EXCEPTION 'ROUTE_STOP_DOES_NOT_BELONG_TO_TRIP';
            END IF;

        END IF;

    END LOOP;


    -- -----------------------------------------------------
    -- Temporarily shift uncompleted stop sequences.
    -- This avoids unique (trip_id, sequence_number)
    -- collisions while applying the new ordering.
    -- -----------------------------------------------------

    SELECT COALESCE(MAX(sequence_number), 0)
         + COUNT(*)::INTEGER
         + 1
    INTO v_offset
    FROM trip_stops
    WHERE trip_id = p_trip_id;

    UPDATE trip_stops
    SET sequence_number = sequence_number + v_offset
    WHERE trip_id = p_trip_id
      AND actual_arrival_at IS NULL
      AND actual_departure_at IS NULL;


    -- -----------------------------------------------------
    -- Apply requested stops
    -- -----------------------------------------------------

    FOR v_stop IN
        SELECT element
        FROM JSONB_ARRAY_ELEMENTS(p_stops) AS element
        ORDER BY (element->>'sequence_number')::INTEGER
    LOOP

        v_sequence_number :=
            (v_stop->>'sequence_number')::INTEGER;

        v_storage_point_id :=
            (v_stop->>'storage_point_id')::UUID;

        v_stop_id := NULLIF(
            v_stop->>'stop_id',
            ''
        )::UUID;

        v_arrival_at := NULLIF(
            v_stop->>'planned_arrival_at',
            ''
        )::TIMESTAMPTZ;

        v_departure_at := NULLIF(
            v_stop->>'planned_departure_at',
            ''
        )::TIMESTAMPTZ;

        IF v_stop_id IS NULL THEN

            INSERT INTO trip_stops (
                trip_id,
                storage_point_id,
                sequence_number,
                planned_arrival_at,
                planned_departure_at
            )
            VALUES (
                p_trip_id,
                v_storage_point_id,
                v_sequence_number,
                v_arrival_at,
                v_departure_at
            );

        ELSE

            UPDATE trip_stops
            SET
                sequence_number = v_sequence_number,
                storage_point_id = v_storage_point_id,
                planned_arrival_at = v_arrival_at,
                planned_departure_at = v_departure_at,
                updated_at = NOW()
            WHERE id = v_stop_id
              AND trip_id = p_trip_id;

        END IF;

    END LOOP;


    -- -----------------------------------------------------
    -- Remove omitted uncompleted stops
    -- -----------------------------------------------------

    DELETE FROM trip_stops ts
    WHERE ts.trip_id = p_trip_id
      AND ts.actual_arrival_at IS NULL
      AND ts.actual_departure_at IS NULL
      AND NOT EXISTS (
          SELECT 1
          FROM JSONB_ARRAY_ELEMENTS(p_stops) AS element
          WHERE element->>'stop_id' = ts.id::TEXT
      );


    -- -----------------------------------------------------
    -- Validate final route
    -- -----------------------------------------------------

    PERFORM validate_trip_route_sequence(p_trip_id);

    v_new_snapshot :=
        get_trip_route_snapshot(p_trip_id);

    PERFORM validate_completed_stops_preserved(
        p_trip_id,
        v_new_snapshot
    );


    -- -----------------------------------------------------
    -- Create new route version
    -- -----------------------------------------------------

    SELECT GREATEST(
        COALESCE(MAX(version_number), 0),
        v_trip.route_version
    ) + 1
    INTO v_new_version
    FROM trip_route_versions
    WHERE trip_id = p_trip_id;

    INSERT INTO trip_route_versions (
        trip_id,
        version_number,
        reason,
        route_snapshot,
        created_by
    )
    VALUES (
        p_trip_id,
        v_new_version,
        BTRIM(p_reason),
        v_new_snapshot,
        p_user_id
    );


    -- -----------------------------------------------------
    -- A changed route invalidates ready status.
    -- A departed trip remains in transit.
    -- -----------------------------------------------------

    UPDATE trips
    SET
        status = CASE
            WHEN status = 'ready' THEN 'planned'
            ELSE status
        END,
        route_version = v_new_version,
        updated_by = p_user_id,
        updated_at = NOW()
    WHERE id = p_trip_id;


    -- -----------------------------------------------------
    -- Record immutable revision history
    -- -----------------------------------------------------

    INSERT INTO trip_route_revision_events (
        trip_id,
        previous_version,
        new_version,
        reason,
        changed_by,
        operation_key,
        previous_route_snapshot,
        new_route_snapshot
    )
    VALUES (
        p_trip_id,
        v_trip.route_version,
        v_new_version,
        BTRIM(p_reason),
        p_user_id,
        p_operation_key,
        v_previous_snapshot,
        v_new_snapshot
    )
    RETURNING id
    INTO v_event_id;

    RETURN v_event_id;
END;
$$;


-- =========================================================
-- 11. VALIDATE ROUTE DEVIATION CREATION
-- =========================================================

CREATE OR REPLACE FUNCTION validate_trip_route_deviation_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_trip RECORD;
BEGIN
    SELECT status, actual_departure_at
    INTO v_trip
    FROM trips
    WHERE id = NEW.trip_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_NOT_FOUND';
    END IF;

    IF v_trip.status <> 'in_transit'
       OR v_trip.actual_departure_at IS NULL THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_REQUIRES_IN_TRANSIT_TRIP';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM users
        WHERE id = NEW.reported_by
          AND is_active = TRUE
          AND deleted_at IS NULL
    ) THEN
        RAISE EXCEPTION 'ACTIVE_USER_REQUIRED';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_trip_route_deviation_insert_guard
BEFORE INSERT
ON trip_route_deviations
FOR EACH ROW
EXECUTE FUNCTION validate_trip_route_deviation_insert();


-- =========================================================
-- 12. VALIDATE ACTUAL ROUTE SEGMENTS
-- =========================================================

CREATE OR REPLACE FUNCTION validate_actual_route_segment()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_trip RECORD;
BEGIN
    SELECT status, actual_departure_at
    INTO v_trip
    FROM trips
    WHERE id = NEW.trip_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_NOT_FOUND';
    END IF;

    IF v_trip.status <> 'in_transit'
       OR v_trip.actual_departure_at IS NULL THEN
        RAISE EXCEPTION 'ACTUAL_ROUTE_REQUIRES_IN_TRANSIT_TRIP';
    END IF;

    IF NEW.started_at < v_trip.actual_departure_at THEN
        RAISE EXCEPTION 'ACTUAL_ROUTE_SEGMENT_PRECEDES_TRIP_DEPARTURE';
    END IF;

    IF NEW.deviation_id IS NOT NULL
       AND NOT EXISTS (
           SELECT 1
           FROM trip_route_deviations
           WHERE id = NEW.deviation_id
             AND trip_id = NEW.trip_id
       ) THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_DOES_NOT_BELONG_TO_TRIP';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_actual_route_segment_validation
BEFORE INSERT
ON trip_actual_route_segments
FOR EACH ROW
EXECUTE FUNCTION validate_actual_route_segment();


-- =========================================================
-- 13. ACTUAL ROUTE SEGMENTS ARE APPEND-ONLY
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_actual_route_segment_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'ACTUAL_ROUTE_SEGMENT_HISTORY_IS_IMMUTABLE';
END;
$$;

CREATE TRIGGER trg_actual_route_segments_immutable
BEFORE UPDATE OR DELETE
ON trip_actual_route_segments
FOR EACH ROW
EXECUTE FUNCTION prevent_actual_route_segment_mutation();


-- =========================================================
-- 14. ROUTE DEVIATION CLOSURE
-- Only ended_at may be set, once.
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

    IF NEW.ended_at IS NULL THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_UPDATE_MUST_SET_END_TIME';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_trip_route_deviation_update_guard
BEFORE UPDATE
ON trip_route_deviations
FOR EACH ROW
EXECUTE FUNCTION validate_trip_route_deviation_update();


CREATE OR REPLACE FUNCTION prevent_trip_route_deviation_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'ROUTE_DEVIATION_HISTORY_IS_IMMUTABLE';
END;
$$;

CREATE TRIGGER trg_trip_route_deviations_immutable
BEFORE DELETE
ON trip_route_deviations
FOR EACH ROW
EXECUTE FUNCTION prevent_trip_route_deviation_delete();

COMMIT;
