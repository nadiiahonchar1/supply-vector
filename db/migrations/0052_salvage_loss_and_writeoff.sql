-- =========================================================
-- 1. LOSS AND WRITEOFF RECONCILIATION
-- =========================================================

CREATE OR REPLACE VIEW
    v_closure_salvage_loss_writeoff_reconciliation
AS
WITH expected_dispositions AS (
    SELECT
        d.id AS disposition_id,
        d.operation_key,
        d.transfer_request_item_id,
        d.shipment_item_id,
        d.disposition_type,
        d.quantity,
        d.reason,
        d.accounting_act_number,
        d.created_by,
        d.responsible_user_id,

        tri.transfer_request_id,
        tri.product_id

    FROM closure_salvage_cargo_dispositions d

    JOIN transfer_request_items tri
        ON tri.id = d.transfer_request_item_id

    JOIN transfer_requests tr
        ON tr.id = tri.transfer_request_id

    WHERE d.disposition_type IN ('loss', 'writeoff')
      AND tr.request_type = 'closure_salvage'
),

recorded_operations AS (
    SELECT
        sco.id AS cargo_operation_id,
        sco.operation_key,
        sco.shipment_item_id,
        sco.operation_type,
        sco.quantity,
        sco.storage_point_id,
        sco.reason_code,
        sco.accounting_act_number,
        sco.performed_by,
        sco.occurred_at

    FROM shipment_cargo_operations sco

    WHERE sco.operation_type IN ('loss', 'writeoff')
),

disposition_reconciliation AS (
    SELECT
        d.disposition_id,
        d.operation_key,

        d.transfer_request_id,
        d.transfer_request_item_id,
        d.shipment_item_id,
        d.product_id,

        d.disposition_type,

        d.quantity::BIGINT AS expected_quantity,
        o.quantity::BIGINT AS executed_quantity,

        d.reason AS expected_reason,
        o.reason_code AS executed_reason,

        d.accounting_act_number
            AS expected_accounting_act_number,

        o.accounting_act_number
            AS executed_accounting_act_number,

        d.created_by AS expected_actor,
        o.performed_by AS executed_by,

        d.responsible_user_id,

        o.storage_point_id AS executed_storage_point_id,

        o.cargo_operation_id,
        o.occurred_at,

        CASE
            WHEN o.cargo_operation_id IS NULL
                THEN 'missing_cargo_operation'

            WHEN o.shipment_item_id
                 IS DISTINCT FROM d.shipment_item_id
                THEN 'shipment_item_mismatch'

            WHEN o.operation_type
                 IS DISTINCT FROM d.disposition_type
                THEN 'operation_type_mismatch'

            WHEN o.quantity
                 IS DISTINCT FROM d.quantity
                THEN 'quantity_mismatch'

            WHEN o.storage_point_id IS NOT NULL
                THEN 'unexpected_storage_point'

            WHEN o.reason_code
                 IS DISTINCT FROM d.reason
                THEN 'reason_mismatch'

            WHEN o.accounting_act_number
                 IS DISTINCT FROM d.accounting_act_number
                THEN 'accounting_act_mismatch'

            WHEN o.performed_by
                 IS DISTINCT FROM d.created_by
                THEN 'actor_mismatch'

            WHEN d.disposition_type = 'writeoff'
             AND NULLIF(
                 BTRIM(o.accounting_act_number),
                 ''
             ) IS NULL
                THEN 'missing_accounting_act'

            WHEN d.disposition_type = 'loss'
             AND o.accounting_act_number IS NOT NULL
                THEN 'unexpected_accounting_act'

            ELSE 'consistent'
        END AS reconciliation_status

    FROM expected_dispositions d

    LEFT JOIN recorded_operations o
        ON o.operation_key = d.operation_key
),

orphan_operations AS (
    SELECT
        NULL::UUID AS disposition_id,
        o.operation_key,

        tri.transfer_request_id,
        tri.id AS transfer_request_item_id,
        o.shipment_item_id,
        si.product_id,

        o.operation_type AS disposition_type,

        NULL::BIGINT AS expected_quantity,
        o.quantity::BIGINT AS executed_quantity,

        NULL::TEXT AS expected_reason,
        o.reason_code AS executed_reason,

        NULL::TEXT AS expected_accounting_act_number,
        o.accounting_act_number
            AS executed_accounting_act_number,

        NULL::UUID AS expected_actor,
        o.performed_by AS executed_by,

        NULL::UUID AS responsible_user_id,

        o.storage_point_id AS executed_storage_point_id,

        o.cargo_operation_id,
        o.occurred_at,

        'operation_without_disposition'::TEXT
            AS reconciliation_status

    FROM recorded_operations o

    JOIN shipment_items si
        ON si.id = o.shipment_item_id

    JOIN transfer_request_sources trs
        ON trs.id = si.transfer_request_source_id

    JOIN transfer_request_items tri
        ON tri.id = trs.transfer_request_item_id

    JOIN transfer_requests tr
        ON tr.id = tri.transfer_request_id

    WHERE tr.request_type = 'closure_salvage'
      AND NOT EXISTS (
          SELECT 1
          FROM closure_salvage_cargo_dispositions d
          WHERE d.operation_key = o.operation_key
      )
)

SELECT
    disposition_id,
    operation_key,

    transfer_request_id,
    transfer_request_item_id,
    shipment_item_id,
    product_id,

    disposition_type,

    expected_quantity,
    executed_quantity,

    expected_reason,
    executed_reason,

    expected_accounting_act_number,
    executed_accounting_act_number,

    expected_actor,
    executed_by,

    responsible_user_id,
    executed_storage_point_id,

    cargo_operation_id,
    occurred_at,

    reconciliation_status

FROM disposition_reconciliation

UNION ALL

SELECT
    disposition_id,
    operation_key,

    transfer_request_id,
    transfer_request_item_id,
    shipment_item_id,
    product_id,

    disposition_type,

    expected_quantity,
    executed_quantity,

    expected_reason,
    executed_reason,

    expected_accounting_act_number,
    executed_accounting_act_number,

    expected_actor,
    executed_by,

    responsible_user_id,
    executed_storage_point_id,

    cargo_operation_id,
    occurred_at,

    reconciliation_status

FROM orphan_operations;


-- =========================================================
-- 2. REQUEST-LEVEL LOSS AND WRITEOFF SUMMARY
-- =========================================================

CREATE OR REPLACE VIEW
    v_closure_salvage_loss_writeoff_summary
AS
SELECT
    tr.id AS transfer_request_id,
    tr.request_number,
    tr.status AS request_status,

    COUNT(r.disposition_id)::BIGINT
        AS disposition_count,

    COUNT(r.cargo_operation_id)::BIGINT
        AS executed_operation_count,

    COUNT(r.disposition_id) FILTER (
        WHERE r.disposition_type = 'loss'
    )::BIGINT AS loss_disposition_count,

    COUNT(r.disposition_id) FILTER (
        WHERE r.disposition_type = 'writeoff'
    )::BIGINT AS writeoff_disposition_count,

    COALESCE(
        SUM(r.expected_quantity) FILTER (
            WHERE r.disposition_type = 'loss'
        ),
        0
    )::BIGINT AS expected_loss_quantity,

    COALESCE(
        SUM(r.expected_quantity) FILTER (
            WHERE r.disposition_type = 'writeoff'
        ),
        0
    )::BIGINT AS expected_writeoff_quantity,

    COALESCE(
        SUM(r.executed_quantity) FILTER (
            WHERE r.disposition_type = 'loss'
        ),
        0
    )::BIGINT AS executed_loss_quantity,

    COALESCE(
        SUM(r.executed_quantity) FILTER (
            WHERE r.disposition_type = 'writeoff'
        ),
        0
    )::BIGINT AS executed_writeoff_quantity,

    COUNT(r.disposition_id) FILTER (
        WHERE r.reconciliation_status = 'consistent'
    )::BIGINT AS consistent_operation_count,

    COUNT(r.disposition_id) FILTER (
        WHERE r.reconciliation_status <> 'consistent'
    )::BIGINT AS inconsistent_operation_count,

    COUNT(*) FILTER (
        WHERE r.reconciliation_status =
            'operation_without_disposition'
    )::BIGINT AS orphan_operation_count,

    CASE
        WHEN COUNT(r.operation_key) = 0
            THEN 'no_loss_or_writeoff'

        WHEN BOOL_AND(
            r.reconciliation_status = 'consistent'
        )
            THEN 'consistent'

        ELSE 'requires_review'
    END AS reconciliation_status

FROM transfer_requests tr

LEFT JOIN v_closure_salvage_loss_writeoff_reconciliation r
    ON r.transfer_request_id = tr.id

WHERE tr.request_type = 'closure_salvage'

GROUP BY
    tr.id,
    tr.request_number,
    tr.status;


-- =========================================================
-- 3. INDEXES
-- =========================================================

CREATE INDEX IF NOT EXISTS
    idx_closure_salvage_dispositions_loss_writeoff
ON closure_salvage_cargo_dispositions (
    operation_key,
    disposition_type
)
WHERE disposition_type IN ('loss', 'writeoff');


CREATE INDEX IF NOT EXISTS
    idx_shipment_cargo_operations_loss_writeoff
ON shipment_cargo_operations (
    operation_key,
    shipment_item_id
)
WHERE operation_type IN ('loss', 'writeoff');


-- =========================================================
-- 4. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regclass(
        'public.closure_salvage_cargo_dispositions'
    ) IS NULL THEN
        RAISE EXCEPTION
            'CLOSURE_SALVAGE_DISPOSITIONS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.shipment_cargo_operations'
    ) IS NULL THEN
        RAISE EXCEPTION
            'SHIPMENT_CARGO_OPERATIONS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.v_closure_salvage_loss_writeoff_reconciliation'
    ) IS NULL THEN
        RAISE EXCEPTION
            'LOSS_WRITEOFF_RECONCILIATION_VIEW_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.v_closure_salvage_loss_writeoff_summary'
    ) IS NULL THEN
        RAISE EXCEPTION
            'LOSS_WRITEOFF_SUMMARY_VIEW_NOT_FOUND';
    END IF;
END;
$$;
