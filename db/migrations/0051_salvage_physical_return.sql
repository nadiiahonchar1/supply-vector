-- =========================================================
-- 1. INDEXES FOR PHYSICAL RETURN RECONCILIATION
-- =========================================================

CREATE INDEX IF NOT EXISTS
    idx_inventory_movements_shipment_return_reconciliation
ON inventory_movements (
    reference_id,
    storage_point_id,
    product_id,
    movement_type
)
WHERE
    reference_type = 'shipment_item'
    AND movement_type = 'shipment_return';


CREATE INDEX IF NOT EXISTS
    idx_shipment_cargo_operations_return_reconciliation
ON shipment_cargo_operations (
    shipment_item_id,
    storage_point_id,
    operation_type
)
WHERE operation_type = 'return';


-- =========================================================
-- 2. CLOSURE SALVAGE PHYSICAL RETURN RECONCILIATION
-- =========================================================

CREATE OR REPLACE VIEW
    v_closure_salvage_physical_return_reconciliation
AS
WITH expected_returns AS (
    SELECT
        d.shipment_item_id,
        d.destination_storage_point_id,

        SUM(d.quantity)::BIGINT
            AS expected_quantity,

        COUNT(*)::BIGINT
            AS disposition_count

    FROM closure_salvage_cargo_dispositions d

    WHERE d.disposition_type = 'return'

    GROUP BY
        d.shipment_item_id,
        d.destination_storage_point_id
),

recorded_operations AS (
    SELECT
        sco.shipment_item_id,
        sco.storage_point_id,

        SUM(sco.quantity)::BIGINT
            AS operation_quantity,

        COUNT(*)::BIGINT
            AS operation_count

    FROM shipment_cargo_operations sco

    JOIN shipment_items si
        ON si.id = sco.shipment_item_id

    JOIN transfer_request_sources trs
        ON trs.id = si.transfer_request_source_id

    JOIN transfer_request_items tri
        ON tri.id = trs.transfer_request_item_id

    JOIN transfer_requests tr
        ON tr.id = tri.transfer_request_id

    WHERE sco.operation_type = 'return'
      AND tr.request_type = 'closure_salvage'

    GROUP BY
        sco.shipment_item_id,
        sco.storage_point_id
),

recorded_inventory_movements AS (
    SELECT
        im.reference_id AS shipment_item_id,
        im.storage_point_id,
        im.product_id,

        SUM(im.quantity)::BIGINT
            AS returned_inventory_quantity,

        COUNT(*)::BIGINT
            AS inventory_movement_count

    FROM inventory_movements im

    WHERE im.reference_type = 'shipment_item'
      AND im.movement_type = 'shipment_return'

    GROUP BY
        im.reference_id,
        im.storage_point_id,
        im.product_id
),

reconciliation_keys AS (
    SELECT
        shipment_item_id,
        destination_storage_point_id AS storage_point_id
    FROM expected_returns

    UNION

    SELECT
        shipment_item_id,
        storage_point_id
    FROM recorded_operations
),

reconciliation AS (
    SELECT
        rk.shipment_item_id,
        rk.storage_point_id,

        si.product_id,
        si.shipment_id,

        COALESCE(er.expected_quantity, 0)::BIGINT
            AS expected_quantity,

        COALESCE(er.disposition_count, 0)::BIGINT
            AS disposition_count,

        COALESCE(ro.operation_quantity, 0)::BIGINT
            AS operation_quantity,

        COALESCE(ro.operation_count, 0)::BIGINT
            AS operation_count,

        COALESCE(rim.returned_inventory_quantity, 0)::BIGINT
            AS returned_inventory_quantity,

        COALESCE(rim.inventory_movement_count, 0)::BIGINT
            AS inventory_movement_count

    FROM reconciliation_keys rk

    JOIN shipment_items si
        ON si.id = rk.shipment_item_id

    LEFT JOIN expected_returns er
        ON er.shipment_item_id = rk.shipment_item_id
       AND er.destination_storage_point_id = rk.storage_point_id

    LEFT JOIN recorded_operations ro
        ON ro.shipment_item_id = rk.shipment_item_id
       AND ro.storage_point_id = rk.storage_point_id

    LEFT JOIN recorded_inventory_movements rim
        ON rim.shipment_item_id = rk.shipment_item_id
       AND rim.storage_point_id = rk.storage_point_id
       AND rim.product_id = si.product_id
)

SELECT
    r.shipment_item_id,
    r.shipment_id,

    s.shipment_number,

    r.product_id,
    r.storage_point_id,

    r.expected_quantity,
    r.disposition_count,

    r.operation_quantity,
    r.operation_count,

    r.returned_inventory_quantity,
    r.inventory_movement_count,

    r.operation_quantity - r.expected_quantity
        AS operation_quantity_difference,

    r.returned_inventory_quantity - r.operation_quantity
        AS inventory_quantity_difference,

    CASE
        WHEN r.expected_quantity = 0
            THEN 'unexpected_return_operation'

        WHEN r.operation_quantity = 0
            THEN 'missing_cargo_operation'

        WHEN r.operation_quantity <> r.expected_quantity
            THEN 'cargo_operation_quantity_mismatch'

        WHEN r.returned_inventory_quantity = 0
            THEN 'missing_inventory_movement'

        WHEN r.returned_inventory_quantity <> r.operation_quantity
            THEN 'inventory_quantity_mismatch'

        ELSE 'consistent'
    END AS reconciliation_status

FROM reconciliation r

JOIN shipments s
    ON s.id = r.shipment_id;


-- =========================================================
-- 3. SUMMARY OF PHYSICAL RETURN RECONCILIATION
-- =========================================================

CREATE OR REPLACE VIEW
    v_closure_salvage_physical_return_summary
AS
SELECT
    tr.id AS transfer_request_id,
    tr.request_number,
    tr.status AS request_status,

    COUNT(*) FILTER (
        WHERE r.reconciliation_status = 'consistent'
    )::BIGINT AS consistent_return_lines,

    COUNT(*) FILTER (
        WHERE r.reconciliation_status <> 'consistent'
    )::BIGINT AS inconsistent_return_lines,

    COALESCE(
        SUM(r.expected_quantity),
        0
    )::BIGINT AS expected_return_quantity,

    COALESCE(
        SUM(r.operation_quantity),
        0
    )::BIGINT AS recorded_return_quantity,

    COALESCE(
        SUM(r.returned_inventory_quantity),
        0
    )::BIGINT AS inventory_return_quantity,

    CASE
        WHEN COUNT(r.shipment_item_id) = 0
            THEN 'no_returns'

        WHEN BOOL_AND(
            r.reconciliation_status = 'consistent'
        )
            THEN 'consistent'

        ELSE 'requires_review'
    END AS reconciliation_status

FROM transfer_requests tr

LEFT JOIN transfer_request_items tri
    ON tri.transfer_request_id = tr.id

LEFT JOIN closure_salvage_cargo_dispositions d
    ON d.transfer_request_item_id = tri.id
   AND d.disposition_type = 'return'

LEFT JOIN v_closure_salvage_physical_return_reconciliation r
    ON r.shipment_item_id = d.shipment_item_id
   AND r.storage_point_id = d.destination_storage_point_id

WHERE tr.request_type = 'closure_salvage'

GROUP BY
    tr.id,
    tr.request_number,
    tr.status;