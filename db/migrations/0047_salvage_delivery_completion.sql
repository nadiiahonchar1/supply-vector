-- =========================================================
-- 1. CLOSURE SALVAGE DELIVERY STATUS
-- =========================================================

CREATE OR REPLACE VIEW v_closure_salvage_delivery_status AS
WITH source_reservations AS (
    SELECT
        ir.transfer_request_source_id,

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
    GROUP BY ir.transfer_request_source_id
),

source_totals AS (
    SELECT
        trs.transfer_request_item_id,

        COALESCE(
            SUM(trs.allocated_quantity),
            0
        )::BIGINT AS allocated_quantity,

        COALESCE(
            SUM(sr.reserved_quantity),
            0
        )::BIGINT AS reserved_quantity,

        COALESCE(
            SUM(sr.consumed_quantity),
            0
        )::BIGINT AS consumed_quantity,

        COALESCE(
            SUM(sr.released_quantity),
            0
        )::BIGINT AS released_quantity,

        COUNT(*) FILTER (
            WHERE trs.is_active = TRUE
        )::INTEGER AS active_source_count

    FROM transfer_request_sources trs

    LEFT JOIN source_reservations sr
        ON sr.transfer_request_source_id = trs.id

    WHERE trs.closure_block_id IS NOT NULL

    GROUP BY trs.transfer_request_item_id
),

shipment_totals AS (
    SELECT
        trs.transfer_request_item_id,

        COUNT(DISTINCT s.id)::INTEGER AS shipment_count

    FROM transfer_request_sources trs

    JOIN shipment_items si
        ON si.transfer_request_source_id = trs.id

    JOIN shipments s
        ON s.id = si.shipment_id
       AND s.status <> 'cancelled'

    WHERE trs.closure_block_id IS NOT NULL

    GROUP BY trs.transfer_request_item_id
),

cargo_totals AS (
    SELECT
        trs.transfer_request_item_id,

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
       AND s.status <> 'cancelled'

    JOIN shipment_cargo_operations sco
        ON sco.shipment_item_id = si.id

    WHERE trs.closure_block_id IS NOT NULL

    GROUP BY trs.transfer_request_item_id
)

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

    COALESCE(st.allocated_quantity, 0)
        AS allocated_quantity,

    COALESCE(st.reserved_quantity, 0)
        AS reserved_quantity,

    COALESCE(st.consumed_quantity, 0)
        AS consumed_quantity,

    COALESCE(st.released_quantity, 0)
        AS released_quantity,

    COALESCE(ct.loaded_quantity, 0)
        AS loaded_quantity,

    COALESCE(ct.unloaded_quantity, 0)
        AS unloaded_before_departure_quantity,

    COALESCE(ct.received_quantity, 0)
        AS received_quantity,

    COALESCE(ct.returned_quantity, 0)
        AS returned_quantity,

    COALESCE(ct.lost_quantity, 0)
        AS lost_quantity,

    COALESCE(ct.written_off_quantity, 0)
        AS written_off_quantity,

    COALESCE(ct.responsibility_transferred_quantity, 0)
        AS responsibility_transferred_quantity,

    COALESCE(ct.unresolved_quantity, 0)
        AS unresolved_quantity,

    GREATEST(
        tri.requested_quantity::BIGINT
        - tri.cancelled_quantity::BIGINT
        - COALESCE(ct.received_quantity, 0),
        0
    )::BIGINT AS remaining_quantity,

    COALESCE(st.active_source_count, 0)
        AS active_source_count,

    COALESCE(sh.shipment_count, 0)
        AS shipment_count

FROM transfer_requests tr

JOIN transfer_request_items tri
    ON tri.transfer_request_id = tr.id

LEFT JOIN source_totals st
    ON st.transfer_request_item_id = tri.id

LEFT JOIN shipment_totals sh
    ON sh.transfer_request_item_id = tri.id

LEFT JOIN cargo_totals ct
    ON ct.transfer_request_item_id = tri.id

WHERE tr.request_type = 'closure_salvage';


-- =========================================================
-- 2. CLOSURE SALVAGE REQUEST EXECUTION SUMMARY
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


-- =========================================================
-- 3. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regclass(
        'public.transfer_requests'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRANSFER_REQUESTS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.transfer_request_items'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEMS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.transfer_request_sources'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCES_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.inventory_reservations'
    ) IS NULL THEN
        RAISE EXCEPTION 'INVENTORY_RESERVATIONS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.shipment_cargo_operations'
    ) IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_CARGO_OPERATIONS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.shipment_items'
    ) IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_ITEMS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.shipments'
    ) IS NULL THEN
        RAISE EXCEPTION 'SHIPMENTS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.v_closure_salvage_delivery_status'
    ) IS NULL THEN
        RAISE EXCEPTION 'CLOSURE_SALVAGE_DELIVERY_VIEW_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.v_closure_salvage_request_execution'
    ) IS NULL THEN
        RAISE EXCEPTION 'CLOSURE_SALVAGE_EXECUTION_VIEW_NOT_FOUND';
    END IF;
END;
$$;
