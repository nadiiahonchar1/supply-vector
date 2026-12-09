BEGIN;


-- =========================================================
-- 1. DISTANCE AND DURATION PER DEVIATION
-- =========================================================

CREATE OR REPLACE VIEW v_trip_route_deviation_distance AS
SELECT
    deviation.id AS deviation_id,
    deviation.trip_id,
    trip.trip_number,
    trip.status AS trip_status,

    deviation.reason,
    deviation.reported_by,
    deviation.started_at,
    deviation.ended_by,
    deviation.ended_at,

    CASE
        WHEN deviation.ended_at IS NULL THEN 'active'
        ELSE 'ended'
    END AS deviation_status,

    CASE
        WHEN deviation.ended_at IS NOT NULL
        THEN ROUND(
            EXTRACT(
                EPOCH FROM (
                    deviation.ended_at - deviation.started_at
                )
            )::NUMERIC / 60,
            2
        )
        ELSE NULL
    END AS duration_minutes,

    COUNT(segment.segment_id)::INTEGER
        AS segment_count,

    COUNT(segment.segment_id) FILTER (
        WHERE segment.coordinates_available
    )::INTEGER AS calculated_segment_count,

    COUNT(segment.segment_id) FILTER (
        WHERE NOT segment.coordinates_available
    )::INTEGER AS missing_coordinate_segment_count,

    CASE
        WHEN COUNT(segment.segment_id) = 0 THEN NULL

        WHEN COUNT(segment.segment_id) FILTER (
            WHERE NOT segment.coordinates_available
        ) > 0 THEN NULL

        ELSE ROUND(
            SUM(segment.distance_km),
            3
        )
    END AS actual_distance_km,

    CASE
        WHEN COUNT(segment.segment_id) = 0 THEN FALSE

        ELSE BOOL_AND(
            segment.coordinates_available
        )
    END AS distance_calculation_complete

FROM trip_route_deviations deviation

JOIN trips trip
    ON trip.id = deviation.trip_id

LEFT JOIN v_trip_actual_route_segment_distances segment
    ON segment.deviation_id = deviation.id

GROUP BY
    deviation.id,
    trip.id,
    trip.trip_number,
    trip.status;


-- =========================================================
-- 2. TRIP DEVIATION SUMMARY
-- =========================================================

CREATE OR REPLACE VIEW v_trip_route_deviation_summary AS
SELECT
    trip.id AS trip_id,
    trip.trip_number,
    trip.status AS trip_status,

    COUNT(deviation.deviation_id)::INTEGER
        AS total_deviations,

    COUNT(deviation.deviation_id) FILTER (
        WHERE deviation.deviation_status = 'active'
    )::INTEGER AS active_deviations,

    COUNT(deviation.deviation_id) FILTER (
        WHERE deviation.deviation_status = 'ended'
    )::INTEGER AS ended_deviations,

    COUNT(deviation.deviation_id) FILTER (
        WHERE deviation.segment_count > 0
    )::INTEGER AS deviations_with_segments,

    COUNT(deviation.deviation_id) FILTER (
        WHERE deviation.segment_count = 0
    )::INTEGER AS deviations_without_segments,

    COUNT(deviation.deviation_id) FILTER (
        WHERE deviation.segment_count > 0
          AND NOT deviation.distance_calculation_complete
    )::INTEGER AS deviations_with_incomplete_distance,

    ROUND(
        SUM(deviation.duration_minutes) FILTER (
            WHERE deviation.deviation_status = 'ended'
        ),
        2
    ) AS total_completed_deviation_minutes,

    ROUND(
        SUM(deviation.actual_distance_km) FILTER (
            WHERE deviation.distance_calculation_complete
        ),
        3
    ) AS total_calculated_deviation_distance_km

FROM trips trip

LEFT JOIN v_trip_route_deviation_distance deviation
    ON deviation.trip_id = trip.id

GROUP BY
    trip.id,
    trip.trip_number,
    trip.status;


-- =========================================================
-- 3. ROUTE SEGMENTS NOT LINKED TO A DEVIATION
-- =========================================================

CREATE OR REPLACE VIEW v_trip_unassigned_route_segment_distance AS
SELECT
    segment.trip_id,
    trip.trip_number,
    trip.status AS trip_status,

    COUNT(segment.segment_id)::INTEGER
        AS segment_count,

    COUNT(segment.segment_id) FILTER (
        WHERE segment.coordinates_available
    )::INTEGER AS calculated_segment_count,

    COUNT(segment.segment_id) FILTER (
        WHERE NOT segment.coordinates_available
    )::INTEGER AS missing_coordinate_segment_count,

    CASE
        WHEN COUNT(segment.segment_id) = 0 THEN NULL

        WHEN COUNT(segment.segment_id) FILTER (
            WHERE NOT segment.coordinates_available
        ) > 0 THEN NULL

        ELSE ROUND(
            SUM(segment.distance_km),
            3
        )
    END AS actual_distance_km,

    COALESCE(
        BOOL_AND(segment.coordinates_available),
        FALSE
    ) AS distance_calculation_complete

FROM v_trip_actual_route_segment_distances segment

JOIN trips trip
    ON trip.id = segment.trip_id

WHERE segment.deviation_id IS NULL

GROUP BY
    segment.trip_id,
    trip.trip_number,
    trip.status;


-- =========================================================
-- 4. COMPLETE TRIP ROUTE DEVIATION DISTANCE REPORT
-- =========================================================

CREATE OR REPLACE VIEW v_trip_route_deviation_distance_report AS
SELECT
    trip.id AS trip_id,
    trip.trip_number,
    trip.status AS trip_status,

    COALESCE(
        deviation_summary.total_deviations,
        0
    ) AS total_deviations,

    COALESCE(
        deviation_summary.active_deviations,
        0
    ) AS active_deviations,

    COALESCE(
        deviation_summary.ended_deviations,
        0
    ) AS ended_deviations,

    deviation_summary.total_completed_deviation_minutes,

    deviation_summary.total_calculated_deviation_distance_km,

    COALESCE(
        unassigned.segment_count,
        0
    ) AS unassigned_segment_count,

    COALESCE(
        unassigned.calculated_segment_count,
        0
    ) AS unassigned_calculated_segment_count,

    COALESCE(
        unassigned.missing_coordinate_segment_count,
        0
    ) AS unassigned_missing_coordinate_segment_count,

    unassigned.actual_distance_km
        AS unassigned_actual_distance_km,

    unassigned.distance_calculation_complete
        AS unassigned_distance_complete

FROM trips trip

LEFT JOIN v_trip_route_deviation_summary deviation_summary
    ON deviation_summary.trip_id = trip.id

LEFT JOIN v_trip_unassigned_route_segment_distance unassigned
    ON unassigned.trip_id = trip.id;


-- =========================================================
-- 5. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regclass(
        'public.trip_route_deviations'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRIP_ROUTE_DEVIATIONS_TABLE_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_actual_route_segment_distances'
    ) IS NULL THEN
        RAISE EXCEPTION 'ACTUAL_ROUTE_SEGMENT_DISTANCE_VIEW_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_route_deviation_distance'
    ) IS NULL THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_DISTANCE_VIEW_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_route_deviation_summary'
    ) IS NULL THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_SUMMARY_VIEW_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_unassigned_route_segment_distance'
    ) IS NULL THEN
        RAISE EXCEPTION 'UNASSIGNED_ROUTE_SEGMENT_DISTANCE_VIEW_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_route_deviation_distance_report'
    ) IS NULL THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_DISTANCE_REPORT_MISSING';
    END IF;
END;
$$;


COMMIT;
