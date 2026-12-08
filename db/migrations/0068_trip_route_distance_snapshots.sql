BEGIN;


-- =========================================================
-- 1. IMMUTABLE ROUTE DISTANCE SNAPSHOTS
-- =========================================================

CREATE TABLE trip_route_distance_snapshots (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    trip_id UUID NOT NULL,

    route_version INTEGER NOT NULL
        CHECK (route_version > 0),

    route_snapshot JSONB NOT NULL
        CHECK (
            JSONB_TYPEOF(route_snapshot) = 'array'
            AND JSONB_ARRAY_LENGTH(route_snapshot) >= 2
        ),

    legs JSONB NOT NULL
        CHECK (
            JSONB_TYPEOF(legs) = 'array'
        ),

    leg_count INTEGER NOT NULL
        CHECK (leg_count > 0),

    calculated_leg_count INTEGER NOT NULL
        CHECK (
            calculated_leg_count >= 0
            AND calculated_leg_count <= leg_count
        ),

    missing_coordinate_leg_count INTEGER NOT NULL
        CHECK (
            missing_coordinate_leg_count >= 0
            AND missing_coordinate_leg_count <= leg_count
        ),

    total_distance_km NUMERIC(14, 3),

    calculation_complete BOOLEAN NOT NULL,

    captured_by UUID NOT NULL
        REFERENCES users(id) ON DELETE RESTRICT,

    captured_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_trip_route_distance_snapshot_version
        FOREIGN KEY (trip_id, route_version)
        REFERENCES trip_route_versions(trip_id, version_number)
        ON DELETE RESTRICT,

    CONSTRAINT uq_trip_route_distance_snapshot
        UNIQUE (trip_id, route_version),

    CONSTRAINT chk_trip_route_distance_snapshot_counts
        CHECK (
            calculated_leg_count
            + missing_coordinate_leg_count
            = leg_count
        ),

    CONSTRAINT chk_trip_route_distance_snapshot_total
        CHECK (
            (
                calculation_complete = TRUE
                AND missing_coordinate_leg_count = 0
                AND calculated_leg_count = leg_count
                AND total_distance_km IS NOT NULL
                AND total_distance_km >= 0
            )
            OR
            (
                calculation_complete = FALSE
                AND missing_coordinate_leg_count > 0
                AND total_distance_km IS NULL
            )
        )
);


CREATE INDEX idx_trip_route_distance_snapshots_trip
    ON trip_route_distance_snapshots(
        trip_id,
        route_version DESC
    );


-- =========================================================
-- 2. SNAPSHOT IMMUTABILITY
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_trip_route_distance_snapshot_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'TRIP_ROUTE_DISTANCE_SNAPSHOT_IMMUTABLE';
END;
$$;


CREATE TRIGGER trg_trip_route_distance_snapshots_immutable
BEFORE UPDATE OR DELETE
ON trip_route_distance_snapshots
FOR EACH ROW
EXECUTE FUNCTION
    prevent_trip_route_distance_snapshot_mutation();


-- =========================================================
-- 3. CAPTURE DISTANCE FOR AN APPROVED ROUTE VERSION
-- =========================================================

CREATE OR REPLACE FUNCTION capture_trip_route_distance_snapshot(
    p_trip_id UUID,
    p_route_version INTEGER,
    p_user_id UUID
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_trip RECORD;
    v_route RECORD;
    v_existing RECORD;

    v_route_snapshot JSONB;
    v_legs JSONB;

    v_leg_count INTEGER;
    v_calculated_count INTEGER;
    v_missing_count INTEGER;

    v_total_distance NUMERIC(14, 3);
    v_complete BOOLEAN;

    v_snapshot_id UUID;
BEGIN
    IF p_trip_id IS NULL
       OR p_route_version IS NULL
       OR p_user_id IS NULL THEN
        RAISE EXCEPTION 'ROUTE_DISTANCE_SNAPSHOT_ARGUMENTS_REQUIRED';
    END IF;


    -- -----------------------------------------------------
    -- Lock trip before reading route state
    -- -----------------------------------------------------

    SELECT
        id,
        route_version,
        status
    INTO v_trip
    FROM trips
    WHERE id = p_trip_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_NOT_FOUND';
    END IF;


    -- -----------------------------------------------------
    -- Validate active user
    -- -----------------------------------------------------

    IF NOT EXISTS (
        SELECT 1
        FROM users
        WHERE id = p_user_id
          AND is_active = TRUE
          AND deleted_at IS NULL
    ) THEN
        RAISE EXCEPTION 'ACTIVE_USER_REQUIRED';
    END IF;


    -- -----------------------------------------------------
    -- Only the current route version can be captured.
    -- -----------------------------------------------------

    IF v_trip.route_version <> p_route_version THEN
        RAISE EXCEPTION 'ROUTE_DISTANCE_VERSION_NOT_CURRENT';
    END IF;


    -- -----------------------------------------------------
    -- The route must have an approval.
    -- -----------------------------------------------------

    IF NOT EXISTS (
        SELECT 1
        FROM trip_route_approvals
        WHERE trip_id = p_trip_id
          AND route_version = p_route_version
    ) THEN
        RAISE EXCEPTION 'TRIP_ROUTE_VERSION_NOT_APPROVED';
    END IF;


    -- -----------------------------------------------------
    -- Load immutable route version
    -- -----------------------------------------------------

    SELECT route_snapshot
    INTO v_route_snapshot
    FROM trip_route_versions
    WHERE trip_id = p_trip_id
      AND version_number = p_route_version;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_ROUTE_VERSION_NOT_FOUND';
    END IF;


    -- Ensure the live route still matches the version.
    IF get_trip_route_snapshot(p_trip_id)
        IS DISTINCT FROM v_route_snapshot THEN
        RAISE EXCEPTION 'TRIP_ROUTE_VERSION_OUTDATED';
    END IF;


    -- -----------------------------------------------------
    -- Idempotency: one snapshot per route version.
    -- -----------------------------------------------------

    SELECT *
    INTO v_existing
    FROM trip_route_distance_snapshots
    WHERE trip_id = p_trip_id
      AND route_version = p_route_version;

    IF FOUND THEN
        RETURN v_existing.id;
    END IF;


    -- -----------------------------------------------------
    -- Calculate each route leg using the coordinates
    -- available at approval time.
    -- -----------------------------------------------------

    WITH route_stops AS (
        SELECT
            (element->>'stop_id')::UUID AS stop_id,
            (element->>'sequence_number')::INTEGER AS sequence_number,
            (element->>'storage_point_id')::UUID AS storage_point_id
        FROM JSONB_ARRAY_ELEMENTS(v_route_snapshot) element
    ),
    stops_with_coordinates AS (
        SELECT
            rs.stop_id,
            rs.sequence_number,
            rs.storage_point_id,
            sp.latitude,
            sp.longitude
        FROM route_stops rs
        JOIN storage_points sp
            ON sp.id = rs.storage_point_id
    ),
    route_legs AS (
        SELECT
            current_stop.stop_id AS from_stop_id,
            next_stop.stop_id AS to_stop_id,

            current_stop.sequence_number AS from_sequence,
            next_stop.sequence_number AS to_sequence,

            current_stop.storage_point_id AS from_storage_point_id,
            next_stop.storage_point_id AS to_storage_point_id,

            current_stop.latitude AS from_latitude,
            current_stop.longitude AS from_longitude,

            next_stop.latitude AS to_latitude,
            next_stop.longitude AS to_longitude

        FROM stops_with_coordinates current_stop
        JOIN stops_with_coordinates next_stop
            ON next_stop.sequence_number =
                current_stop.sequence_number + 1
    ),
    calculated_legs AS (
        SELECT
            from_stop_id,
            to_stop_id,
            from_sequence,
            to_sequence,
            from_storage_point_id,
            to_storage_point_id,

            from_latitude,
            from_longitude,
            to_latitude,
            to_longitude,

            CASE
                WHEN from_latitude IS NOT NULL
                 AND from_longitude IS NOT NULL
                 AND to_latitude IS NOT NULL
                 AND to_longitude IS NOT NULL
                THEN calculate_distance_km(
                    from_latitude,
                    from_longitude,
                    to_latitude,
                    to_longitude
                )
                ELSE NULL
            END AS distance_km

        FROM route_legs
    )
    SELECT
        COUNT(*)::INTEGER,

        COUNT(*) FILTER (
            WHERE distance_km IS NOT NULL
        )::INTEGER,

        COUNT(*) FILTER (
            WHERE distance_km IS NULL
        )::INTEGER,

        CASE
            WHEN COUNT(*) FILTER (
                WHERE distance_km IS NULL
            ) > 0 THEN NULL
            ELSE ROUND(SUM(distance_km), 3)
        END,

        COALESCE(
            JSONB_AGG(
                JSONB_BUILD_OBJECT(
                    'from_stop_id', from_stop_id,
                    'to_stop_id', to_stop_id,

                    'from_sequence', from_sequence,
                    'to_sequence', to_sequence,

                    'from_storage_point_id',
                        from_storage_point_id,

                    'to_storage_point_id',
                        to_storage_point_id,

                    'from_latitude', from_latitude,
                    'from_longitude', from_longitude,

                    'to_latitude', to_latitude,
                    'to_longitude', to_longitude,

                    'distance_km', distance_km,

                    'coordinates_available',
                        distance_km IS NOT NULL
                )
                ORDER BY from_sequence
            ),
            '[]'::JSONB
        )

    INTO
        v_leg_count,
        v_calculated_count,
        v_missing_count,
        v_total_distance,
        v_legs

    FROM calculated_legs;


    IF v_leg_count < 1 THEN
        RAISE EXCEPTION 'ROUTE_DISTANCE_REQUIRES_AT_LEAST_ONE_LEG';
    END IF;

    v_complete := v_missing_count = 0;


    -- -----------------------------------------------------
    -- Persist immutable distance snapshot
    -- -----------------------------------------------------

    INSERT INTO trip_route_distance_snapshots (
        trip_id,
        route_version,
        route_snapshot,
        legs,
        leg_count,
        calculated_leg_count,
        missing_coordinate_leg_count,
        total_distance_km,
        calculation_complete,
        captured_by
    )
    VALUES (
        p_trip_id,
        p_route_version,
        v_route_snapshot,
        v_legs,
        v_leg_count,
        v_calculated_count,
        v_missing_count,
        v_total_distance,
        v_complete,
        p_user_id
    )
    RETURNING id
    INTO v_snapshot_id;

    RETURN v_snapshot_id;
END;
$$;


-- =========================================================
-- 4. AUTOMATIC SNAPSHOT AFTER ROUTE APPROVAL
-- =========================================================

CREATE OR REPLACE FUNCTION capture_trip_route_distance_after_approval()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM capture_trip_route_distance_snapshot(
        NEW.trip_id,
        NEW.route_version,
        NEW.approved_by
    );

    RETURN NEW;
END;
$$;


CREATE TRIGGER trg_trip_route_distance_snapshot_after_approval
AFTER INSERT
ON trip_route_approvals
FOR EACH ROW
EXECUTE FUNCTION
    capture_trip_route_distance_after_approval();


-- =========================================================
-- 5. IMMUTABLE HISTORICAL DISTANCE VIEW
-- =========================================================

CREATE OR REPLACE VIEW v_trip_route_distance_history AS
SELECT
    snapshot.id AS snapshot_id,

    snapshot.trip_id,
    t.trip_number,

    snapshot.route_version,

    snapshot.leg_count,
    snapshot.calculated_leg_count,
    snapshot.missing_coordinate_leg_count,

    snapshot.total_distance_km,
    snapshot.calculation_complete,

    snapshot.captured_by,
    snapshot.captured_at

FROM trip_route_distance_snapshots snapshot
JOIN trips t
    ON t.id = snapshot.trip_id;


-- =========================================================
-- 6. CURRENT APPROVED ROUTE DISTANCE
-- =========================================================

CREATE OR REPLACE VIEW v_trip_current_approved_route_distance AS
SELECT
    t.id AS trip_id,
    t.trip_number,
    t.status,
    t.route_version,

    snapshot.id AS distance_snapshot_id,
    snapshot.total_distance_km,
    snapshot.calculation_complete,
    snapshot.leg_count,
    snapshot.calculated_leg_count,
    snapshot.missing_coordinate_leg_count,
    snapshot.captured_at

FROM trips t
LEFT JOIN trip_route_distance_snapshots snapshot
    ON snapshot.trip_id = t.id
   AND snapshot.route_version = t.route_version
WHERE EXISTS (
    SELECT 1
    FROM trip_route_approvals approval
    WHERE approval.trip_id = t.id
      AND approval.route_version = t.route_version
);


-- =========================================================
-- 7. FUNCTION PRIVILEGES
-- =========================================================

REVOKE ALL ON FUNCTION
    prevent_trip_route_distance_snapshot_mutation()
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    capture_trip_route_distance_snapshot(UUID, INTEGER, UUID)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    capture_trip_route_distance_after_approval()
FROM PUBLIC;


-- =========================================================
-- 8. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regclass(
        'public.trip_route_distance_snapshots'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRIP_ROUTE_DISTANCE_SNAPSHOTS_TABLE_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_route_distance_history'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRIP_ROUTE_DISTANCE_HISTORY_VIEW_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_current_approved_route_distance'
    ) IS NULL THEN
        RAISE EXCEPTION 'CURRENT_APPROVED_ROUTE_DISTANCE_VIEW_MISSING';
    END IF;

    IF to_regprocedure(
        'public.capture_trip_route_distance_snapshot(uuid,integer,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION 'CAPTURE_ROUTE_DISTANCE_FUNCTION_MISSING';
    END IF;
END;
$$;


COMMIT;
