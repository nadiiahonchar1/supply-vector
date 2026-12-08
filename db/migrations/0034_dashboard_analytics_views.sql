
BEGIN;

-- =========================================================
-- 1. INVENTORY OVERVIEW
-- =========================================================

CREATE OR REPLACE VIEW v_inventory_overview AS
SELECT
    a.inventory_id,

    a.storage_point_id,
    a.storage_point_name,
    sp.city,
    a.storage_point_status,

    a.product_id,
    a.sku,
    a.product_name,
    p.weight_kg,
    p.volume_m3,

    a.physical_quantity,
    a.reserved_quantity,
    a.blocked_quantity,
    a.closure_blocked_quantity,

    a.calculated_available_quantity,
    a.effective_available_quantity AS available_quantity,

    a.physical_quantity
        - a.reserved_quantity
        - a.blocked_quantity
        - a.closure_blocked_quantity
        AS unadjusted_available_quantity,

    i.updated_at

FROM v_inventory_effective_availability a

JOIN storage_points sp
    ON sp.id = a.storage_point_id

JOIN products p
    ON p.id = a.product_id

JOIN inventory i
    ON i.id = a.inventory_id;


-- =========================================================
-- 2. TRANSFER REQUEST OVERVIEW
-- =========================================================

CREATE OR REPLACE VIEW v_transfer_request_overview AS
SELECT
    tr.id,
    tr.request_number,

    tr.destination_storage_point_id,
    destination.name AS destination_storage_point_name,

    tr.created_by,
    tr.status,
    tr.priority,
    tr.urgent_approval_status,

    tr.created_at,
    tr.updated_at,
    tr.submitted_at,
    tr.approved_at,
    tr.completed_at,
    tr.cancelled_at,

    COALESCE(items.product_count, 0)
        AS product_count,

    COALESCE(items.requested_quantity, 0)
        AS requested_quantity,

    COALESCE(items.cancelled_quantity, 0)
        AS cancelled_quantity,

    COALESCE(sources.source_allocation_count, 0)
        AS source_allocation_count

FROM transfer_requests tr

JOIN storage_points destination
    ON destination.id = tr.destination_storage_point_id

LEFT JOIN LATERAL (
    SELECT
        COUNT(*) AS product_count,

        COALESCE(
            SUM(tri.requested_quantity),
            0
        ) AS requested_quantity,

        COALESCE(
            SUM(tri.cancelled_quantity),
            0
        ) AS cancelled_quantity

    FROM transfer_request_items tri
    WHERE tri.transfer_request_id = tr.id
) items ON TRUE

LEFT JOIN LATERAL (
    SELECT
        COUNT(*) AS source_allocation_count

    FROM transfer_request_sources trs
    WHERE trs.transfer_request_id = tr.id
) sources ON TRUE;


-- =========================================================
-- 3. SHIPMENT OVERVIEW
-- =========================================================

CREATE OR REPLACE VIEW v_shipment_overview AS
SELECT
    s.id,
    s.shipment_number,

    s.transfer_request_id,
    s.source_storage_point_id,
    s.destination_storage_point_id,
    s.trip_id,

    source.name AS source_storage_point_name,
    destination.name AS destination_storage_point_name,

    s.status,
    s.created_by,
    s.created_at,

    COALESCE(cargo.item_count, 0)
        AS item_count,

    COALESCE(cargo.planned_quantity, 0)
        AS planned_quantity,

    COALESCE(cargo.loaded_quantity, 0)
        AS loaded_quantity,

    COALESCE(cargo.unloaded_quantity, 0)
        AS unloaded_before_departure_quantity,

    COALESCE(cargo.received_quantity, 0)
        AS received_quantity,

    COALESCE(cargo.returned_quantity, 0)
        AS returned_quantity,

    COALESCE(cargo.lost_quantity, 0)
        AS lost_quantity,

    COALESCE(cargo.written_off_quantity, 0)
        AS written_off_quantity,

    COALESCE(cargo.transferred_quantity, 0)
        AS responsibility_transferred_quantity,

    COALESCE(cargo.unresolved_quantity, 0)
        AS unresolved_quantity

FROM shipments s

JOIN storage_points source
    ON source.id = s.source_storage_point_id

JOIN storage_points destination
    ON destination.id = s.destination_storage_point_id

LEFT JOIN LATERAL (
    SELECT
        COUNT(DISTINCT si.id) AS item_count,

        COALESCE(
            SUM(si.planned_quantity),
            0
        ) AS planned_quantity,

        COALESCE(
            SUM(co.quantity) FILTER (
                WHERE co.operation_type = 'load'
            ),
            0
        ) AS loaded_quantity,

        COALESCE(
            SUM(co.quantity) FILTER (
                WHERE co.operation_type = 'unload_before_departure'
            ),
            0
        ) AS unloaded_quantity,

        COALESCE(
            SUM(co.quantity) FILTER (
                WHERE co.operation_type = 'receive'
            ),
            0
        ) AS received_quantity,

        COALESCE(
            SUM(co.quantity) FILTER (
                WHERE co.operation_type = 'return'
            ),
            0
        ) AS returned_quantity,

        COALESCE(
            SUM(co.quantity) FILTER (
                WHERE co.operation_type = 'loss'
            ),
            0
        ) AS lost_quantity,

        COALESCE(
            SUM(co.quantity) FILTER (
                WHERE co.operation_type = 'writeoff'
            ),
            0
        ) AS written_off_quantity,

        COALESCE(
            SUM(co.quantity) FILTER (
                WHERE co.operation_type = 'responsibility_transfer'
            ),
            0
        ) AS transferred_quantity,

        (
            COALESCE(
                SUM(co.quantity) FILTER (
                    WHERE co.operation_type = 'load'
                ),
                0
            )
            -
            COALESCE(
                SUM(co.quantity) FILTER (
                    WHERE co.operation_type IN (
                        'unload_before_departure',
                        'receive',
                        'return',
                        'loss',
                        'writeoff'
                    )
                ),
                0
            )
        ) AS unresolved_quantity

    FROM shipment_items si

    LEFT JOIN shipment_cargo_operations co
        ON co.shipment_item_id = si.id

    WHERE si.shipment_id = s.id
) cargo ON TRUE;


-- =========================================================
-- 4. TRIP OVERVIEW
-- =========================================================

CREATE OR REPLACE VIEW v_trip_overview AS
SELECT
    t.id,
    t.trip_number,

    t.vehicle_id,
    v.registration_number,

    t.driver_id,
    driver.first_name AS driver_first_name,
    driver.last_name AS driver_last_name,

    t.status,

    t.planned_departure_at,
    t.actual_departure_at,
    t.completed_at,
    t.cancelled_at,

    t.route_version,
    t.created_at,

    COALESCE(stops.stop_count, 0)
        AS stop_count,

    COALESCE(stops.arrived_stop_count, 0)
        AS arrived_stop_count,

    COALESCE(stops.departed_stop_count, 0)
        AS departed_stop_count,

    COALESCE(shipments.shipment_count, 0)
        AS shipment_count,

    COALESCE(shipments.unresolved_cargo_quantity, 0)
        AS unresolved_cargo_quantity,

    COALESCE(incidents.incident_count, 0)
        AS incident_count,

    COALESCE(incidents.accident_count, 0)
        AS accident_count

FROM trips t

JOIN vehicles v
    ON v.id = t.vehicle_id

JOIN employees driver
    ON driver.id = t.driver_id

LEFT JOIN LATERAL (
    SELECT
        COUNT(*) AS stop_count,

        COUNT(*) FILTER (
            WHERE ts.actual_arrival_at IS NOT NULL
        ) AS arrived_stop_count,

        COUNT(*) FILTER (
            WHERE ts.actual_departure_at IS NOT NULL
        ) AS departed_stop_count

    FROM trip_stops ts
    WHERE ts.trip_id = t.id
) stops ON TRUE

LEFT JOIN LATERAL (
    SELECT
        COUNT(*) AS shipment_count,

        COALESCE(
            SUM(cargo.unresolved_quantity),
            0
        ) AS unresolved_cargo_quantity

    FROM shipments s

    LEFT JOIN LATERAL (
        SELECT
            COALESCE(
                SUM(co.quantity) FILTER (
                    WHERE co.operation_type = 'load'
                ),
                0
            )
            -
            COALESCE(
                SUM(co.quantity) FILTER (
                    WHERE co.operation_type IN (
                        'unload_before_departure',
                        'receive',
                        'return',
                        'loss',
                        'writeoff'
                    )
                ),
                0
            ) AS unresolved_quantity

        FROM shipment_items si

        LEFT JOIN shipment_cargo_operations co
            ON co.shipment_item_id = si.id

        WHERE si.shipment_id = s.id
    ) cargo ON TRUE

    WHERE s.trip_id = t.id
) shipments ON TRUE

LEFT JOIN LATERAL (
    SELECT
        COUNT(*) AS incident_count,

        COUNT(*) FILTER (
            WHERE ti.incident_type = 'accident'
        ) AS accident_count

    FROM trip_incidents ti
    WHERE ti.trip_id = t.id
) incidents ON TRUE;


-- =========================================================
-- 5. TRIP CARGO UTILIZATION
-- =========================================================

CREATE OR REPLACE VIEW v_trip_cargo_utilization AS
WITH item_operations AS (
    SELECT
        s.trip_id,
        si.id AS shipment_item_id,
        si.product_id,

        (
            COALESCE(
                SUM(co.quantity) FILTER (
                    WHERE co.operation_type = 'load'
                ),
                0
            )
            -
            COALESCE(
                SUM(co.quantity) FILTER (
                    WHERE co.operation_type IN (
                        'unload_before_departure',
                        'receive',
                        'return',
                        'loss',
                        'writeoff'
                    )
                ),
                0
            )
        ) AS onboard_quantity

    FROM shipments s

    JOIN shipment_items si
        ON si.shipment_id = s.id

    LEFT JOIN shipment_cargo_operations co
        ON co.shipment_item_id = si.id

    WHERE s.trip_id IS NOT NULL

    GROUP BY
        s.trip_id,
        si.id,
        si.product_id
),

trip_cargo AS (
    SELECT
        io.trip_id,

        SUM(
            io.onboard_quantity * p.weight_kg
        ) FILTER (
            WHERE p.weight_kg IS NOT NULL
        ) AS known_weight_kg,

        SUM(
            io.onboard_quantity * p.volume_m3
        ) FILTER (
            WHERE p.volume_m3 IS NOT NULL
        ) AS known_volume_m3,

        BOOL_OR(
            io.onboard_quantity > 0
            AND p.weight_kg IS NULL
        ) AS has_unknown_weight,

        BOOL_OR(
            io.onboard_quantity > 0
            AND p.volume_m3 IS NULL
        ) AS has_unknown_volume,

        COALESCE(
            SUM(io.onboard_quantity),
            0
        ) AS onboard_quantity

    FROM item_operations io

    JOIN products p
        ON p.id = io.product_id

    GROUP BY io.trip_id
)

SELECT
    t.id AS trip_id,
    t.trip_number,
    t.status AS trip_status,

    v.id AS vehicle_id,
    v.registration_number,

    v.max_weight_kg,
    v.max_volume_m3,

    CASE
        WHEN COALESCE(cargo.has_unknown_weight, FALSE)
            THEN NULL
        ELSE COALESCE(cargo.known_weight_kg, 0)
    END AS loaded_weight_kg,

    CASE
        WHEN COALESCE(cargo.has_unknown_volume, FALSE)
            THEN NULL
        ELSE COALESCE(cargo.known_volume_m3, 0)
    END AS loaded_volume_m3,

    COALESCE(cargo.onboard_quantity, 0)
        AS onboard_quantity,

    COALESCE(cargo.has_unknown_weight, FALSE)
        AS has_unknown_weight,

    COALESCE(cargo.has_unknown_volume, FALSE)
        AS has_unknown_volume,

    CASE
        WHEN COALESCE(cargo.has_unknown_weight, FALSE)
            THEN NULL

        WHEN v.max_weight_kg <= 0
            THEN NULL

        ELSE ROUND(
            COALESCE(cargo.known_weight_kg, 0)
            / v.max_weight_kg * 100,
            2
        )
    END AS weight_utilization_percent,

    CASE
        WHEN COALESCE(cargo.has_unknown_volume, FALSE)
            THEN NULL

        WHEN v.max_volume_m3 <= 0
            THEN NULL

        ELSE ROUND(
            COALESCE(cargo.known_volume_m3, 0)
            / v.max_volume_m3 * 100,
            2
        )
    END AS volume_utilization_percent

FROM trips t

JOIN vehicles v
    ON v.id = t.vehicle_id

LEFT JOIN trip_cargo cargo
    ON cargo.trip_id = t.id;


-- =========================================================
-- 6. UNRESOLVED SHIPMENT CARGO
-- =========================================================

CREATE OR REPLACE VIEW v_unresolved_shipment_cargo AS
SELECT
    si.id AS shipment_item_id,

    si.shipment_id,
    s.shipment_number,
    s.trip_id,
    s.status AS shipment_status,

    si.product_id,
    p.sku,
    p.name AS product_name,

    balance.loaded_quantity,
    balance.unloaded_quantity,
    balance.received_quantity,
    balance.returned_quantity,
    balance.lost_quantity,
    balance.written_off_quantity,
    balance.transferred_quantity,
    balance.unresolved_quantity

FROM shipment_items si

JOIN shipments s
    ON s.id = si.shipment_id

JOIN products p
    ON p.id = si.product_id

CROSS JOIN LATERAL (
    SELECT
        COALESCE(
            SUM(co.quantity) FILTER (
                WHERE co.operation_type = 'load'
            ),
            0
        ) AS loaded_quantity,

        COALESCE(
            SUM(co.quantity) FILTER (
                WHERE co.operation_type = 'unload_before_departure'
            ),
            0
        ) AS unloaded_quantity,

        COALESCE(
            SUM(co.quantity) FILTER (
                WHERE co.operation_type = 'receive'
            ),
            0
        ) AS received_quantity,

        COALESCE(
            SUM(co.quantity) FILTER (
                WHERE co.operation_type = 'return'
            ),
            0
        ) AS returned_quantity,

        COALESCE(
            SUM(co.quantity) FILTER (
                WHERE co.operation_type = 'loss'
            ),
            0
        ) AS lost_quantity,

        COALESCE(
            SUM(co.quantity) FILTER (
                WHERE co.operation_type = 'writeoff'
            ),
            0
        ) AS written_off_quantity,

        COALESCE(
            SUM(co.quantity) FILTER (
                WHERE co.operation_type = 'responsibility_transfer'
            ),
            0
        ) AS transferred_quantity,

        (
            COALESCE(
                SUM(co.quantity) FILTER (
                    WHERE co.operation_type = 'load'
                ),
                0
            )
            -
            COALESCE(
                SUM(co.quantity) FILTER (
                    WHERE co.operation_type IN (
                        'unload_before_departure',
                        'receive',
                        'return',
                        'loss',
                        'writeoff'
                    )
                ),
                0
            )
        ) AS unresolved_quantity

    FROM shipment_cargo_operations co
    WHERE co.shipment_item_id = si.id
) balance

WHERE balance.unresolved_quantity > 0;


-- =========================================================
-- 7. DASHBOARD SUMMARY
-- =========================================================

CREATE OR REPLACE VIEW v_dashboard_summary AS
SELECT
    (
        SELECT COUNT(*)
        FROM transfer_requests
        WHERE status = 'draft'
    ) AS draft_transfer_requests,

    (
        SELECT COUNT(*)
        FROM transfer_requests
        WHERE status = 'pending'
    ) AS pending_transfer_requests,

    (
        SELECT COUNT(*)
        FROM transfer_requests
        WHERE status = 'approved'
    ) AS approved_transfer_requests,

    (
        SELECT COUNT(*)
        FROM transfer_requests
        WHERE status = 'in_progress'
    ) AS in_progress_transfer_requests,

    (
        SELECT COUNT(*)
        FROM transfer_requests
        WHERE status = 'partially_fulfilled'
    ) AS partially_fulfilled_transfer_requests,

    (
        SELECT COUNT(*)
        FROM shipments
        WHERE status IN ('pending', 'in_transit')
    ) AS active_shipments,

    (
        SELECT COUNT(*)
        FROM trips
        WHERE status = 'planned'
    ) AS planned_trips,

    (
        SELECT COUNT(*)
        FROM trips
        WHERE status = 'ready'
    ) AS ready_trips,

    (
        SELECT COUNT(*)
        FROM trips
        WHERE status = 'in_transit'
    ) AS trips_in_transit,

    (
        SELECT COUNT(*)
        FROM trip_incidents
        WHERE occurred_at >= NOW() - INTERVAL '24 hours'
    ) AS incidents_last_24_hours,

    (
        SELECT COUNT(*)
        FROM trip_incidents
        WHERE incident_type = 'accident'
          AND occurred_at >= NOW() - INTERVAL '24 hours'
    ) AS accidents_last_24_hours,

    (
        SELECT COUNT(*)
        FROM v_unresolved_shipment_cargo
    ) AS unresolved_cargo_items,

    (
        SELECT COUNT(*)
        FROM storage_points
        WHERE status = 'unavailable'
    ) AS unavailable_storage_points,

    (
        SELECT COUNT(*)
        FROM storage_points
        WHERE status = 'closed'
    ) AS closed_storage_points;

COMMIT;
