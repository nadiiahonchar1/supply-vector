BEGIN;


-- =========================================================
-- 1. DISTANCE REPORT FOR EVERY APPROVED ROUTE VERSION
-- =========================================================

CREATE OR REPLACE VIEW v_trip_route_distance_version_report AS
SELECT
    snapshot.id AS snapshot_id,

    snapshot.trip_id,
    t.trip_number,
    t.status AS trip_status,

    snapshot.route_version,

    snapshot.total_distance_km AS planned_distance_km,
    snapshot.calculation_complete AS planned_distance_complete,

    snapshot.leg_count AS planned_leg_count,
    snapshot.calculated_leg_count AS planned_calculated_leg_count,
    snapshot.missing_coordinate_leg_count
        AS planned_missing_coordinate_leg_count,

    actual.actual_distance_km,
    actual.segment_count AS actual_segment_count,
    actual.calculated_segment_count,
    actual.missing_coordinate_segment_count,
    actual.distance_calculation_complete
        AS actual_distance_complete,

    CASE
        WHEN snapshot.calculation_complete
         AND actual.distance_calculation_complete
        THEN ROUND(
            actual.actual_distance_km
            - snapshot.total_distance_km,
            3
        )
        ELSE NULL
    END AS distance_difference_km,

    CASE
        WHEN snapshot.calculation_complete
         AND actual.distance_calculation_complete
         AND snapshot.total_distance_km > 0
        THEN ROUND(
            (
                actual.actual_distance_km
                - snapshot.total_distance_km
            )
            / snapshot.total_distance_km
            * 100,
            2
        )
        ELSE NULL
    END AS distance_difference_percent,

    snapshot.captured_at AS planned_distance_captured_at

FROM trip_route_distance_snapshots snapshot

JOIN trips t
    ON t.id = snapshot.trip_id

LEFT JOIN v_trip_actual_route_distance actual
    ON actual.trip_id = snapshot.trip_id;


-- =========================================================
-- 2. CURRENT APPROVED ROUTE DISTANCE REPORT
-- =========================================================

CREATE OR REPLACE VIEW v_trip_distance_reporting AS
SELECT
    t.id AS trip_id,
    t.trip_number,
    t.status AS trip_status,

    t.route_version AS current_route_version,

    report.snapshot_id,
    report.route_version AS measured_route_version,

    report.planned_distance_km,
    report.planned_distance_complete,
    report.planned_leg_count,
    report.planned_calculated_leg_count,
    report.planned_missing_coordinate_leg_count,

    report.actual_distance_km,
    report.actual_distance_complete,
    report.actual_segment_count,
    report.calculated_segment_count,
    report.missing_coordinate_segment_count,

    report.distance_difference_km,
    report.distance_difference_percent,

    CASE
        WHEN report.snapshot_id IS NULL
            THEN 'not_approved'

        WHEN report.route_version <> t.route_version
            THEN 'previous_route_version'

        WHEN NOT report.planned_distance_complete
            THEN 'planned_distance_incomplete'

        WHEN report.actual_segment_count = 0
            THEN 'actual_distance_not_recorded'

        WHEN NOT report.actual_distance_complete
            THEN 'actual_distance_incomplete'

        ELSE 'complete'
    END AS distance_reporting_status,

    report.planned_distance_captured_at

FROM trips t

LEFT JOIN LATERAL (
    SELECT *
    FROM v_trip_route_distance_version_report r
    WHERE r.trip_id = t.id
      AND r.route_version = t.route_version
    LIMIT 1
) report ON TRUE;


-- =========================================================
-- 3. TRIP DISTANCE REPORTING SUMMARY
-- =========================================================

CREATE OR REPLACE VIEW v_trip_distance_reporting_summary AS
SELECT
    COUNT(*)::BIGINT AS total_trips,

    COUNT(*) FILTER (
        WHERE distance_reporting_status = 'not_approved'
    )::BIGINT AS trips_without_approved_route,

    COUNT(*) FILTER (
        WHERE distance_reporting_status = 'complete'
    )::BIGINT AS trips_with_complete_distance,

    COUNT(*) FILTER (
        WHERE distance_reporting_status =
            'planned_distance_incomplete'
    )::BIGINT AS trips_with_incomplete_planned_distance,

    COUNT(*) FILTER (
        WHERE distance_reporting_status =
            'actual_distance_not_recorded'
    )::BIGINT AS trips_without_actual_distance,

    COUNT(*) FILTER (
        WHERE distance_reporting_status =
            'actual_distance_incomplete'
    )::BIGINT AS trips_with_incomplete_actual_distance,

    COUNT(*) FILTER (
        WHERE distance_reporting_status =
            'previous_route_version'
    )::BIGINT AS trips_with_outdated_route_snapshot,

    ROUND(
        SUM(planned_distance_km) FILTER (
            WHERE distance_reporting_status = 'complete'
        ),
        3
    ) AS total_planned_distance_km,

    ROUND(
        SUM(actual_distance_km) FILTER (
            WHERE distance_reporting_status = 'complete'
        ),
        3
    ) AS total_actual_distance_km,

    ROUND(
        SUM(distance_difference_km) FILTER (
            WHERE distance_reporting_status = 'complete'
        ),
        3
    ) AS total_distance_difference_km

FROM v_trip_distance_reporting;


-- =========================================================
-- 4. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regclass(
        'public.trip_route_distance_snapshots'
    ) IS NULL THEN
        RAISE EXCEPTION
            'TRIP_ROUTE_DISTANCE_SNAPSHOTS_TABLE_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_actual_route_distance'
    ) IS NULL THEN
        RAISE EXCEPTION
            'ACTUAL_ROUTE_DISTANCE_VIEW_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_route_distance_version_report'
    ) IS NULL THEN
        RAISE EXCEPTION
            'TRIP_ROUTE_DISTANCE_VERSION_REPORT_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_distance_reporting'
    ) IS NULL THEN
        RAISE EXCEPTION
            'TRIP_DISTANCE_REPORTING_VIEW_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_distance_reporting_summary'
    ) IS NULL THEN
        RAISE EXCEPTION
            'TRIP_DISTANCE_REPORTING_SUMMARY_MISSING';
    END IF;
END;
$$;


COMMIT;
