-- =========================================================
-- 1. VALIDATE RESPONSIBLE EMPLOYEE
-- =========================================================

CREATE OR REPLACE FUNCTION
    validate_closure_salvage_disposition_responsible_user()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM users u
        JOIN employees e
            ON e.user_id = u.id
        WHERE u.id = NEW.responsible_user_id
          AND u.is_active = TRUE
          AND u.deleted_at IS NULL
          AND e.is_active = TRUE
    ) THEN
        RAISE EXCEPTION 'ACTIVE_RESPONSIBLE_EMPLOYEE_REQUIRED';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER
    trg_validate_closure_salvage_responsible_user
BEFORE INSERT
ON closure_salvage_cargo_dispositions
FOR EACH ROW
EXECUTE FUNCTION
    validate_closure_salvage_disposition_responsible_user();


-- =========================================================
-- 2. VERIFY DISPOSITION EXECUTION
-- =========================================================

CREATE OR REPLACE VIEW
    v_closure_salvage_disposition_execution_integrity
AS
SELECT
    d.id AS disposition_id,
    d.operation_key,

    tr.id AS transfer_request_id,
    tr.request_number,
    tr.status AS request_status,

    d.transfer_request_item_id,
    d.shipment_item_id,

    d.disposition_type,
    d.quantity AS expected_quantity,

    d.destination_storage_point_id,
    d.return_disposition,

    d.responsible_user_id,
    d.created_by,

    sco.id AS cargo_operation_id,
    sco.operation_type AS executed_operation_type,
    sco.quantity AS executed_quantity,
    sco.storage_point_id AS executed_storage_point_id,
    sco.reason_code AS executed_reason,
    sco.accounting_act_number AS executed_accounting_act_number,
    sco.performed_by AS executed_by,

    CASE
        WHEN sco.id IS NULL
            THEN 'pending_execution'

        WHEN sco.shipment_item_id
             IS DISTINCT FROM d.shipment_item_id
            THEN 'shipment_item_mismatch'

        WHEN sco.operation_type
             IS DISTINCT FROM d.disposition_type
            THEN 'operation_type_mismatch'

        WHEN sco.quantity
             IS DISTINCT FROM d.quantity
            THEN 'quantity_mismatch'

        WHEN sco.storage_point_id
             IS DISTINCT FROM d.destination_storage_point_id
            THEN 'storage_point_mismatch'

        WHEN sco.reason_code
             IS DISTINCT FROM d.reason
            THEN 'reason_mismatch'

        WHEN sco.accounting_act_number
             IS DISTINCT FROM d.accounting_act_number
            THEN 'accounting_act_mismatch'

        WHEN sco.performed_by
             IS DISTINCT FROM d.created_by
            THEN 'actor_mismatch'

        ELSE 'consistent'
    END AS integrity_status

FROM closure_salvage_cargo_dispositions d

JOIN transfer_request_items tri
    ON tri.id = d.transfer_request_item_id

JOIN transfer_requests tr
    ON tr.id = tri.transfer_request_id

LEFT JOIN shipment_cargo_operations sco
    ON sco.operation_key = d.operation_key;


-- =========================================================
-- 3. DETECT CLOSURE SALVAGE OPERATIONS WITHOUT DISPOSITIONS
-- =========================================================

CREATE OR REPLACE VIEW
    v_closure_salvage_orphan_cargo_operations
AS
SELECT
    tr.id AS transfer_request_id,
    tr.request_number,

    tri.id AS transfer_request_item_id,
    si.id AS shipment_item_id,

    sco.id AS cargo_operation_id,
    sco.operation_key,
    sco.operation_type,
    sco.quantity,
    sco.storage_point_id,
    sco.reason_code,
    sco.accounting_act_number,
    sco.performed_by,
    sco.occurred_at

FROM shipment_cargo_operations sco

JOIN shipment_items si
    ON si.id = sco.shipment_item_id

JOIN transfer_request_sources trs
    ON trs.id = si.transfer_request_source_id

JOIN transfer_request_items tri
    ON tri.id = trs.transfer_request_item_id

JOIN transfer_requests tr
    ON tr.id = tri.transfer_request_id

WHERE tr.request_type = 'closure_salvage'
  AND sco.operation_type IN ('return', 'loss', 'writeoff')
  AND NOT EXISTS (
      SELECT 1
      FROM closure_salvage_cargo_dispositions d
      WHERE d.operation_key = sco.operation_key
  );


-- =========================================================
-- 4. REQUEST-LEVEL DISPOSITION INTEGRITY
-- =========================================================

CREATE OR REPLACE VIEW
    v_closure_salvage_disposition_integrity_summary
AS
SELECT
    tr.id AS transfer_request_id,
    tr.request_number,
    tr.status AS request_status,

    COUNT(i.disposition_id)::BIGINT
        AS disposition_count,

    COUNT(i.disposition_id) FILTER (
        WHERE i.disposition_type = 'return'
    )::BIGINT AS return_count,

    COUNT(i.disposition_id) FILTER (
        WHERE i.disposition_type = 'loss'
    )::BIGINT AS loss_count,

    COUNT(i.disposition_id) FILTER (
        WHERE i.disposition_type = 'writeoff'
    )::BIGINT AS writeoff_count,

    COALESCE(
        SUM(i.expected_quantity),
        0
    )::BIGINT AS expected_disposition_quantity,

    COALESCE(
        SUM(i.executed_quantity),
        0
    )::BIGINT AS executed_disposition_quantity,

    COUNT(i.disposition_id) FILTER (
        WHERE i.integrity_status = 'consistent'
    )::BIGINT AS consistent_count,

    COUNT(i.disposition_id) FILTER (
        WHERE i.integrity_status <> 'consistent'
    )::BIGINT AS inconsistent_count,

    COUNT(o.cargo_operation_id)::BIGINT
        AS orphan_operation_count,

    CASE
        WHEN COUNT(i.disposition_id) = 0
         AND COUNT(o.cargo_operation_id) = 0
            THEN 'no_dispositions'

        WHEN COUNT(o.cargo_operation_id) = 0
         AND COUNT(i.disposition_id) FILTER (
             WHERE i.integrity_status <> 'consistent'
         ) = 0
            THEN 'consistent'

        ELSE 'requires_review'
    END AS integrity_status

FROM transfer_requests tr

LEFT JOIN v_closure_salvage_disposition_execution_integrity i
    ON i.transfer_request_id = tr.id

LEFT JOIN v_closure_salvage_orphan_cargo_operations o
    ON o.transfer_request_id = tr.id

WHERE tr.request_type = 'closure_salvage'

GROUP BY
    tr.id,
    tr.request_number,
    tr.status;