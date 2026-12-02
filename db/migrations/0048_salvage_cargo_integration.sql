-- =========================================================
-- 1. CLOSURE SALVAGE CARGO OPERATION HISTORY
-- =========================================================

CREATE OR REPLACE VIEW v_closure_salvage_cargo_operations AS
SELECT
    tr.id AS transfer_request_id,
    tr.request_number,
    tr.status AS request_status,
    tr.storage_point_closure_id,

    tri.id AS transfer_request_item_id,
    tri.product_id,

    trs.id AS transfer_request_source_id,
    trs.source_storage_point_id,
    trs.allocated_quantity,
    trs.is_active,
    trs.closure_block_id,
    trs.closure_inspection_id,

    s.id AS shipment_id,
    s.shipment_number,
    s.status AS shipment_status,

    si.id AS shipment_item_id,
    si.planned_quantity,

    sco.id AS cargo_operation_id,
    sco.operation_type,
    sco.quantity,
    sco.operation_key,
    sco.storage_point_id AS operation_storage_point_id,
    sco.from_user_id,
    sco.to_user_id,
    sco.reason_code,
    sco.accounting_act_number,
    sco.comment,
    sco.performed_by,
    sco.occurred_at,
    sco.created_at AS operation_created_at

FROM transfer_requests tr

JOIN transfer_request_items tri
    ON tri.transfer_request_id = tr.id

JOIN transfer_request_sources trs
    ON trs.transfer_request_item_id = tri.id

JOIN shipment_items si
    ON si.transfer_request_source_id = trs.id

JOIN shipments s
    ON s.id = si.shipment_id

JOIN shipment_cargo_operations sco
    ON sco.shipment_item_id = si.id

WHERE tr.request_type = 'closure_salvage';


-- =========================================================
-- 2. CLOSURE SALVAGE CARGO OPERATION SUMMARY
-- =========================================================

CREATE OR REPLACE VIEW v_closure_salvage_cargo_operation_summary AS
SELECT
    tr.id AS transfer_request_id,
    tr.request_number,
    tr.status AS request_status,
    tr.storage_point_closure_id,

    tri.id AS transfer_request_item_id,
    tri.product_id,

    trs.id AS transfer_request_source_id,
    trs.source_storage_point_id,
    trs.allocated_quantity,
    trs.is_active,
    trs.closure_block_id,
    trs.closure_inspection_id,

    COALESCE(shipment_totals.shipment_count, 0)
        AS shipment_count,

    COALESCE(shipment_totals.planned_quantity, 0)
        AS planned_quantity,

    COALESCE(operation_totals.loaded_quantity, 0)
        AS loaded_quantity,

    COALESCE(operation_totals.unloaded_before_departure_quantity, 0)
        AS unloaded_before_departure_quantity,

    COALESCE(operation_totals.received_quantity, 0)
        AS received_quantity,

    COALESCE(operation_totals.returned_quantity, 0)
        AS returned_quantity,

    COALESCE(operation_totals.lost_quantity, 0)
        AS lost_quantity,

    COALESCE(operation_totals.written_off_quantity, 0)
        AS written_off_quantity,

    COALESCE(operation_totals.responsibility_transferred_quantity, 0)
        AS responsibility_transferred_quantity,

    (
        COALESCE(operation_totals.loaded_quantity, 0)
        - COALESCE(operation_totals.unloaded_before_departure_quantity, 0)
        - COALESCE(operation_totals.received_quantity, 0)
        - COALESCE(operation_totals.returned_quantity, 0)
        - COALESCE(operation_totals.lost_quantity, 0)
        - COALESCE(operation_totals.written_off_quantity, 0)
    )::BIGINT AS unresolved_quantity

FROM transfer_requests tr

JOIN transfer_request_items tri
    ON tri.transfer_request_id = tr.id

JOIN transfer_request_sources trs
    ON trs.transfer_request_item_id = tri.id

LEFT JOIN LATERAL (
    SELECT
        COUNT(DISTINCT s.id)::INTEGER AS shipment_count,

        COALESCE(
            SUM(si.planned_quantity),
            0
        )::BIGINT AS planned_quantity

    FROM shipment_items si

    JOIN shipments s
        ON s.id = si.shipment_id
       AND s.status <> 'cancelled'

    WHERE si.transfer_request_source_id = trs.id
) shipment_totals ON TRUE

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
        )::BIGINT AS unloaded_before_departure_quantity,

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
        )::BIGINT AS responsibility_transferred_quantity

    FROM shipment_items si

    JOIN shipments s
        ON s.id = si.shipment_id
       AND s.status <> 'cancelled'

    JOIN shipment_cargo_operations sco
        ON sco.shipment_item_id = si.id

    WHERE si.transfer_request_source_id = trs.id
) operation_totals ON TRUE

WHERE tr.request_type = 'closure_salvage';