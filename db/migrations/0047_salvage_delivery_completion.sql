-- =========================================================
-- 1. CLOSURE SALVAGE DELIVERY STATUS VIEW
-- =========================================================

CREATE OR REPLACE VIEW v_closure_salvage_delivery_status AS
SELECT
    tr.id AS transfer_request_id,
    tr.request_number,
    tr.status AS request_status,
    tr.priority,
    tr.storage_point_closure_id,
    tr.destination_storage_point_id,

    tri.id AS transfer_request_item_id,
    tri.product_id,
    tri.requested_quantity,
    tri.cancelled_quantity,

    COALESCE(source_totals.allocated_quantity, 0)
        AS allocated_quantity,

    COALESCE(source_totals.reserved_quantity, 0)
        AS reserved_quantity,

    COALESCE(source_totals.consumed_quantity, 0)
        AS consumed_quantity,

    COALESCE(source_totals.released_quantity, 0)
        AS released_quantity,

    COALESCE(cargo_totals.loaded_quantity, 0)
        AS loaded_quantity,

    COALESCE(cargo_totals.unloaded_quantity, 0)
        AS unloaded_before_departure_quantity,

    COALESCE(cargo_totals.received_quantity, 0)
        AS received_quantity,

    COALESCE(cargo_totals.returned_quantity, 0)
        AS returned_quantity,

    COALESCE(cargo_totals.lost_quantity, 0)
        AS lost_quantity,

    COALESCE(cargo_totals.written_off_quantity, 0)
        AS written_off_quantity,

    COALESCE(cargo_totals.responsibility_transferred_quantity, 0)
        AS responsibility_transferred_quantity,

    COALESCE(cargo_totals.unresolved_quantity, 0)
        AS unresolved_quantity,

    GREATEST(
        COALESCE(source_totals.allocated_quantity, 0)
        - COALESCE(cargo_totals.received_quantity, 0)
        - COALESCE(cargo_totals.returned_quantity, 0)
        - COALESCE(cargo_totals.lost_quantity, 0)
        - COALESCE(cargo_totals.written_off_quantity, 0)
        - COALESCE(tri.cancelled_quantity, 0),
        0
    ) AS remaining_quantity,

    COALESCE(source_totals.active_source_count, 0)
        AS active_source_count,

    COALESCE(source_totals.shipment_count, 0)
        AS shipment_count

FROM transfer_requests tr

JOIN transfer_request_items tri
    ON tri.transfer_request_id = tr.id

LEFT JOIN LATERAL (
    SELECT
        COALESCE(
            SUM(source_data.allocated_quantity),
            0
        )::BIGINT AS allocated_quantity,

        COALESCE(
            SUM(source_data.reserved_quantity),
            0
        )::BIGINT AS reserved_quantity,

        COALESCE(
            SUM(source_data.consumed_quantity),
            0
        )::BIGINT AS consumed_quantity,

        COALESCE(
            SUM(source_data.released_quantity),
            0
        )::BIGINT AS released_quantity,

        COUNT(*) FILTER (
            WHERE source_data.is_active
        )::INTEGER AS active_source_count,

        COALESCE(
            shipment_totals.shipment_count,
            0
        )::INTEGER AS shipment_count

    FROM (
        SELECT
            trs.id,
            trs.is_active,
            trs.allocated_quantity,

            COALESCE(reservation_totals.reserved_quantity, 0)
                AS reserved_quantity,

            COALESCE(reservation_totals.consumed_quantity, 0)
                AS consumed_quantity,

            COALESCE(reservation_totals.released_quantity, 0)
                AS released_quantity

        FROM transfer_request_sources trs

        LEFT JOIN LATERAL (
            SELECT
                COALESCE(
                    SUM(ir.reserved_quantity),
                    0
                )::BIGINT AS reserved_quantity,

                COALESCE(
                    SUM(ir.consumed_quantity),
                    0
                )::BIGINT AS consumed_quantity,

                COALESCE(
                    SUM(ir.released_quantity),
                    0
                )::BIGINT AS released_quantity

            FROM inventory_reservations ir

            WHERE ir.transfer_request_source_id = trs.id
        ) reservation_totals ON TRUE

        WHERE trs.transfer_request_item_id = tri.id
          AND trs.closure_block_id IS NOT NULL
    ) source_data

    LEFT JOIN LATERAL (
        SELECT
            COUNT(DISTINCT s.id)::INTEGER AS shipment_count

        FROM transfer_request_sources trs

        JOIN shipment_items si
            ON si.transfer_request_source_id = trs.id

        JOIN shipments s
            ON s.id = si.shipment_id
           AND s.status <> 'cancelled'

        WHERE trs.transfer_request_item_id = tri.id
          AND trs.closure_block_id IS NOT NULL
    ) shipment_totals ON TRUE

) source_totals ON TRUE

LEFT JOIN LATERAL (
    SELECT
        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'load'
            ),
            0
        )::BIGINT AS loaded_quantity,

        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'unload_before_departure'
            ),
            0
        )::BIGINT AS unloaded_quantity,

        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'receive'
            ),
            0
        )::BIGINT AS received_quantity,

        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'return'
            ),
            0
        )::BIGINT AS returned_quantity,

        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'loss'
            ),
            0
        )::BIGINT AS lost_quantity,

        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'writeoff'
            ),
            0
        )::BIGINT AS written_off_quantity,

        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'responsibility_transfer'
            ),
            0
        )::BIGINT AS responsibility_transferred_quantity,

        (
            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'load'
                ),
                0
            )
            -
            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'unload_before_departure'
                ),
                0
            )
            -
            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'receive'
                ),
                0
            )
            -
            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'return'
                ),
                0
            )
            -
            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'loss'
                ),
                0
            )
            -
            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'writeoff'
                ),
                0
            )
        )::BIGINT AS unresolved_quantity

    FROM transfer_request_sources trs

    JOIN shipment_items si
        ON si.transfer_request_source_id = trs.id

    JOIN shipments s
        ON s.id = si.shipment_id

    JOIN shipment_cargo_operations sco
        ON sco.shipment_item_id = si.id

    WHERE trs.transfer_request_item_id = tri.id
      AND trs.closure_block_id IS NOT NULL
      AND s.status <> 'cancelled'

) cargo_totals ON TRUE

WHERE tr.request_type = 'closure_salvage';


-- =========================================================
-- 2. CLOSURE SALVAGE REQUEST SUMMARY VIEW
-- =========================================================

CREATE OR REPLACE VIEW v_closure_salvage_request_execution AS
SELECT
    d.transfer_request_id,
    d.request_number,
    d.request_status,
    d.priority,
    d.storage_point_closure_id,
    d.destination_storage_point_id,

    COUNT(*)::INTEGER AS item_count,

    COALESCE(
        SUM(d.allocated_quantity),
        0
    )::BIGINT AS allocated_quantity,

    COALESCE(
        SUM(d.received_quantity),
        0
    )::BIGINT AS received_quantity,

    COALESCE(
        SUM(d.returned_quantity),
        0
    )::BIGINT AS returned_quantity,

    COALESCE(
        SUM(d.lost_quantity),
        0
    )::BIGINT AS lost_quantity,

    COALESCE(
        SUM(d.written_off_quantity),
        0
    )::BIGINT AS written_off_quantity,

    COALESCE(
        SUM(d.unresolved_quantity),
        0
    )::BIGINT AS unresolved_quantity,

    COALESCE(
        SUM(d.remaining_quantity),
        0
    )::BIGINT AS remaining_quantity,

    COALESCE(
        SUM(d.cancelled_quantity),
        0
    )::BIGINT AS cancelled_quantity,

    COALESCE(
        SUM(d.shipment_count),
        0
    )::BIGINT AS shipment_count,

    BOOL_AND(
        d.unresolved_quantity = 0
    ) AS has_no_unresolved_cargo,

    BOOL_AND(
        d.remaining_quantity = 0
    ) AS is_fully_resolved

FROM v_closure_salvage_delivery_status d

GROUP BY
    d.transfer_request_id,
    d.request_number,
    d.request_status,
    d.priority,
    d.storage_point_closure_id,
    d.destination_storage_point_id;