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
WITH source_shipments AS (
    SELECT
        trs.id AS transfer_request_source_id,

        COUNT(DISTINCT s.id) FILTER (
            WHERE s.status <> 'cancelled'
        )::INTEGER AS shipment_count,

        COALESCE(
            SUM(si.planned_quantity) FILTER (
                WHERE s.status <> 'cancelled'
            ),
            0
        )::BIGINT AS planned_quantity

    FROM transfer_request_sources trs

    JOIN shipment_items si
        ON si.transfer_request_source_id = trs.id

    JOIN shipments s
        ON s.id = si.shipment_id

    GROUP BY trs.id
),

shipment_item_balances AS (
    SELECT
        si.id AS shipment_item_id,
        si.transfer_request_source_id,

        balance.planned_quantity,
        balance.loaded_quantity,
        balance.unloaded_before_departure_quantity,
        balance.received_quantity,
        balance.returned_quantity,
        balance.lost_quantity,
        balance.written_off_quantity,
        balance.responsibility_transferred_quantity,
        balance.unresolved_quantity,
        balance.remaining_to_load

    FROM shipment_items si

    CROSS JOIN LATERAL
        get_shipment_item_physical_cargo_balance(si.id) balance
),

source_cargo_totals AS (
    SELECT
        sib.transfer_request_source_id,

        COALESCE(
            SUM(sib.loaded_quantity),
            0
        )::BIGINT AS loaded_quantity,

        COALESCE(
            SUM(sib.unloaded_before_departure_quantity),
            0
        )::BIGINT AS unloaded_before_departure_quantity,

        COALESCE(
            SUM(sib.received_quantity),
            0
        )::BIGINT AS received_quantity,

        COALESCE(
            SUM(sib.returned_quantity),
            0
        )::BIGINT AS returned_quantity,

        COALESCE(
            SUM(sib.lost_quantity),
            0
        )::BIGINT AS lost_quantity,

        COALESCE(
            SUM(sib.written_off_quantity),
            0
        )::BIGINT AS written_off_quantity,

        COALESCE(
            SUM(sib.responsibility_transferred_quantity),
            0
        )::BIGINT AS responsibility_transferred_quantity,

        COALESCE(
            SUM(sib.unresolved_quantity),
            0
        )::BIGINT AS unresolved_quantity,

        COALESCE(
            SUM(sib.remaining_to_load),
            0
        )::BIGINT AS remaining_to_load

    FROM shipment_item_balances sib

    GROUP BY sib.transfer_request_source_id
),

source_operation_counts AS (
    SELECT
        si.transfer_request_source_id,

        COUNT(sco.id)::BIGINT AS cargo_operation_count,

        MAX(sco.occurred_at) AS last_operation_at

    FROM shipment_items si

    JOIN shipment_cargo_operations sco
        ON sco.shipment_item_id = si.id

    GROUP BY si.transfer_request_source_id
)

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

    COALESCE(
        ss.shipment_count,
        0
    )::INTEGER AS shipment_count,

    COALESCE(
        ss.planned_quantity,
        0
    )::BIGINT AS planned_quantity,

    COALESCE(
        ct.loaded_quantity,
        0
    )::BIGINT AS loaded_quantity,

    COALESCE(
        ct.unloaded_before_departure_quantity,
        0
    )::BIGINT AS unloaded_before_departure_quantity,

    COALESCE(
        ct.received_quantity,
        0
    )::BIGINT AS received_quantity,

    COALESCE(
        ct.returned_quantity,
        0
    )::BIGINT AS returned_quantity,

    COALESCE(
        ct.lost_quantity,
        0
    )::BIGINT AS lost_quantity,

    COALESCE(
        ct.written_off_quantity,
        0
    )::BIGINT AS written_off_quantity,

    COALESCE(
        ct.responsibility_transferred_quantity,
        0
    )::BIGINT AS responsibility_transferred_quantity,

    COALESCE(
        ct.unresolved_quantity,
        0
    )::BIGINT AS unresolved_quantity,

    COALESCE(
        ct.remaining_to_load,
        0
    )::BIGINT AS remaining_to_load,

    COALESCE(
        oc.cargo_operation_count,
        0
    )::BIGINT AS cargo_operation_count,

    oc.last_operation_at

FROM transfer_requests tr

JOIN transfer_request_items tri
    ON tri.transfer_request_id = tr.id

JOIN transfer_request_sources trs
    ON trs.transfer_request_item_id = tri.id

LEFT JOIN source_shipments ss
    ON ss.transfer_request_source_id = trs.id

LEFT JOIN source_cargo_totals ct
    ON ct.transfer_request_source_id = trs.id

LEFT JOIN source_operation_counts oc
    ON oc.transfer_request_source_id = trs.id

WHERE tr.request_type = 'closure_salvage';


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
        'public.shipment_cargo_operations'
    ) IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_CARGO_OPERATIONS_TABLE_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.get_shipment_item_physical_cargo_balance(uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION 'PHYSICAL_CARGO_BALANCE_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.v_closure_salvage_cargo_operations'
    ) IS NULL THEN
        RAISE EXCEPTION 'CLOSURE_SALVAGE_CARGO_OPERATIONS_VIEW_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.v_closure_salvage_cargo_operation_summary'
    ) IS NULL THEN
        RAISE EXCEPTION 'CLOSURE_SALVAGE_CARGO_SUMMARY_VIEW_NOT_FOUND';
    END IF;
END;
$$;
