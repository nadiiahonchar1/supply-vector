BEGIN;


-- =========================================================
-- 1. DISTANCE CALCULATION FUNCTION
-- =========================================================

CREATE OR REPLACE FUNCTION calculate_distance_km(
    p_start_latitude NUMERIC,
    p_start_longitude NUMERIC,
    p_end_latitude NUMERIC,
    p_end_longitude NUMERIC
)
RETURNS NUMERIC
LANGUAGE plpgsql
IMMUTABLE
STRICT
PARALLEL SAFE
AS $$
DECLARE
    v_lat1 DOUBLE PRECISION;
    v_lon1 DOUBLE PRECISION;
    v_lat2 DOUBLE PRECISION;
    v_lon2 DOUBLE PRECISION;

    v_latitude_delta DOUBLE PRECISION;
    v_longitude_delta DOUBLE PRECISION;

    v_a DOUBLE PRECISION;
    v_c DOUBLE PRECISION;

    v_earth_radius_km CONSTANT DOUBLE PRECISION := 6371.0088;
BEGIN
    IF p_start_latitude NOT BETWEEN -90 AND 90
       OR p_end_latitude NOT BETWEEN -90 AND 90
       OR p_start_longitude NOT BETWEEN -180 AND 180
       OR p_end_longitude NOT BETWEEN -180 AND 180 THEN
        RAISE EXCEPTION 'INVALID_ROUTE_COORDINATES';
    END IF;

    v_lat1 := RADIANS(p_start_latitude::DOUBLE PRECISION);
    v_lon1 := RADIANS(p_start_longitude::DOUBLE PRECISION);

    v_lat2 := RADIANS(p_end_latitude::DOUBLE PRECISION);
    v_lon2 := RADIANS(p_end_longitude::DOUBLE PRECISION);

    v_latitude_delta := v_lat2 - v_lat1;
    v_longitude_delta := v_lon2 - v_lon1;

    v_a :=
        POWER(SIN(v_latitude_delta / 2), 2)
        +
        COS(v_lat1)
        * COS(v_lat2)
        * POWER(SIN(v_longitude_delta / 2), 2);

    -- Protect against floating-point rounding outside [0, 1].
    v_a := GREATEST(0.0, LEAST(1.0, v_a));

    v_c := 2 * ATAN2(
        SQRT(v_a),
        SQRT(1 - v_a)
    );

    RETURN ROUND(
        (v_earth_radius_km * v_c)::NUMERIC,
        3
    );
END;
$$;


-- =========================================================
-- 2. PLANNED ROUTE LEG DISTANCES
-- =========================================================

CREATE OR REPLACE VIEW v_trip_planned_route_legs AS
WITH ordered_stops AS (
    SELECT
        ts.trip_id,
        ts.id AS from_stop_id,
        ts.sequence_number AS from_sequence,
        ts.storage_point_id AS from_storage_point_id,

        sp.latitude AS from_latitude,
        sp.longitude AS from_longitude,

        LEAD(ts.id) OVER (
            PARTITION BY ts.trip_id
            ORDER BY ts.sequence_number
        ) AS to_stop_id,

        LEAD(ts.sequence_number) OVER (
            PARTITION BY ts.trip_id
            ORDER BY ts.sequence_number
        ) AS to_sequence,

        LEAD(ts.storage_point_id) OVER (
            PARTITION BY ts.trip_id
            ORDER BY ts.sequence_number
        ) AS to_storage_point_id,

        LEAD(sp.latitude) OVER (
            PARTITION BY ts.trip_id
            ORDER BY ts.sequence_number
        ) AS to_latitude,

        LEAD(sp.longitude) OVER (
            PARTITION BY ts.trip_id
            ORDER BY ts.sequence_number
        ) AS to_longitude

    FROM trip_stops ts
    JOIN storage_points sp
        ON sp.id = ts.storage_point_id
)
SELECT
    trip_id,
    from_stop_id,
    to_stop_id,

    from_sequence,
    to_sequence,

    from_storage_point_id,
    to_storage_point_id,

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
    END AS distance_km,

    (
        from_latitude IS NOT NULL
        AND from_longitude IS NOT NULL
        AND to_latitude IS NOT NULL
        AND to_longitude IS NOT NULL
    ) AS coordinates_available

FROM ordered_stops
WHERE to_stop_id IS NOT NULL;


-- =========================================================
-- 3. PLANNED ROUTE DISTANCE SUMMARY
-- =========================================================

CREATE OR REPLACE VIEW v_trip_planned_route_distance AS
SELECT
    t.id AS trip_id,
    t.trip_number,
    t.status,
    t.route_version,

    COUNT(legs.to_stop_id)::INTEGER AS route_leg_count,

    COUNT(*) FILTER (
        WHERE legs.coordinates_available
    )::INTEGER AS calculated_leg_count,

    COUNT(*) FILTER (
        WHERE NOT legs.coordinates_available
    )::INTEGER AS missing_coordinate_leg_count,

    CASE
        WHEN COUNT(legs.to_stop_id) = 0 THEN NULL

        WHEN COUNT(*) FILTER (
            WHERE NOT legs.coordinates_available
        ) > 0 THEN NULL

        ELSE ROUND(SUM(legs.distance_km), 3)
    END AS planned_distance_km,

    COALESCE(
        BOOL_AND(legs.coordinates_available),
        FALSE
    ) AS distance_calculation_complete

FROM trips t
LEFT JOIN v_trip_planned_route_legs legs
    ON legs.trip_id = t.id
GROUP BY
    t.id,
    t.trip_number,
    t.status,
    t.route_version;


-- =========================================================
-- 4. ACTUAL ROUTE SEGMENT DISTANCES
-- =========================================================

CREATE OR REPLACE VIEW v_trip_actual_route_segment_distances AS
SELECT
    segment.id AS segment_id,
    segment.trip_id,
    segment.deviation_id,
    segment.sequence,

    segment.started_at,
    segment.ended_at,

    segment.start_latitude,
    segment.start_longitude,
    segment.end_latitude,
    segment.end_longitude,

    CASE
        WHEN segment.start_latitude IS NOT NULL
         AND segment.start_longitude IS NOT NULL
         AND segment.end_latitude IS NOT NULL
         AND segment.end_longitude IS NOT NULL
        THEN calculate_distance_km(
            segment.start_latitude,
            segment.start_longitude,
            segment.end_latitude,
            segment.end_longitude
        )
        ELSE NULL
    END AS distance_km,

    (
        segment.start_latitude IS NOT NULL
        AND segment.start_longitude IS NOT NULL
        AND segment.end_latitude IS NOT NULL
        AND segment.end_longitude IS NOT NULL
    ) AS coordinates_available

FROM trip_actual_route_segments segment;


-- =========================================================
-- 5. ACTUAL ROUTE DISTANCE SUMMARY
-- =========================================================

CREATE OR REPLACE VIEW v_trip_actual_route_distance AS
SELECT
    t.id AS trip_id,
    t.trip_number,
    t.status,

    COUNT(segment.segment_id)::INTEGER AS segment_count,

    COUNT(*) FILTER (
        WHERE segment.coordinates_available
    )::INTEGER AS calculated_segment_count,

    COUNT(*) FILTER (
        WHERE NOT segment.coordinates_available
    )::INTEGER AS missing_coordinate_segment_count,

    CASE
        WHEN COUNT(segment.segment_id) = 0 THEN NULL

        WHEN COUNT(*) FILTER (
            WHERE NOT segment.coordinates_available
        ) > 0 THEN NULL

        ELSE ROUND(SUM(segment.distance_km), 3)
    END AS actual_distance_km,

    COALESCE(
        BOOL_AND(segment.coordinates_available),
        FALSE
    ) AS distance_calculation_complete

FROM trips t
LEFT JOIN v_trip_actual_route_segment_distances segment
    ON segment.trip_id = t.id
GROUP BY
    t.id,
    t.trip_number,
    t.status;


-- =========================================================
-- 6. COMBINED ROUTE DISTANCE REPORT
-- =========================================================

CREATE OR REPLACE VIEW v_trip_route_distance_summary AS
SELECT
    t.id AS trip_id,
    t.trip_number,
    t.status,
    t.route_version,

    planned.planned_distance_km,
    planned.route_leg_count,
    planned.calculated_leg_count AS planned_calculated_leg_count,
    planned.missing_coordinate_leg_count AS planned_missing_coordinate_leg_count,
    planned.distance_calculation_complete AS planned_distance_complete,

    actual.actual_distance_km,
    actual.segment_count AS actual_segment_count,
    actual.calculated_segment_count,
    actual.missing_coordinate_segment_count,
    actual.distance_calculation_complete AS actual_distance_complete

FROM trips t
JOIN v_trip_planned_route_distance planned
    ON planned.trip_id = t.id
JOIN v_trip_actual_route_distance actual
    ON actual.trip_id = t.id;


-- =========================================================
-- 7. FUNCTION PRIVILEGES
-- =========================================================

REVOKE ALL ON FUNCTION
    calculate_distance_km(NUMERIC, NUMERIC, NUMERIC, NUMERIC)
FROM PUBLIC;


-- =========================================================
-- 8. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.calculate_distance_km(numeric,numeric,numeric,numeric)'
    ) IS NULL THEN
        RAISE EXCEPTION 'DISTANCE_CALCULATION_FUNCTION_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_planned_route_legs'
    ) IS NULL THEN
        RAISE EXCEPTION 'PLANNED_ROUTE_LEGS_VIEW_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_planned_route_distance'
    ) IS NULL THEN
        RAISE EXCEPTION 'PLANNED_ROUTE_DISTANCE_VIEW_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_actual_route_segment_distances'
    ) IS NULL THEN
        RAISE EXCEPTION 'ACTUAL_ROUTE_SEGMENT_DISTANCE_VIEW_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_actual_route_distance'
    ) IS NULL THEN
        RAISE EXCEPTION 'ACTUAL_ROUTE_DISTANCE_VIEW_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_route_distance_summary'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRIP_ROUTE_DISTANCE_SUMMARY_VIEW_MISSING';
    END IF;
END;
$$;


COMMIT;
