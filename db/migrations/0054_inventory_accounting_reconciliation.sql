-- =========================================================
-- 1. RESERVATION JOURNAL TOTALS
-- =========================================================

CREATE OR REPLACE VIEW
    v_inventory_reservation_accounting
AS
WITH movement_totals AS (
    SELECT
        m.reservation_id,

        COALESCE(
            SUM(m.quantity) FILTER (
                WHERE m.movement_type = 'reserve'
            ),
            0
        )::BIGINT AS journal_reserved_quantity,

        COALESCE(
            SUM(m.quantity) FILTER (
                WHERE m.movement_type = 'consume'
            ),
            0
        )::BIGINT AS journal_consumed_quantity,

        COALESCE(
            SUM(m.quantity) FILTER (
                WHERE m.movement_type = 'release'
            ),
            0
        )::BIGINT AS journal_released_quantity

    FROM inventory_reservation_movements m
    GROUP BY m.reservation_id
)

SELECT
    r.id AS reservation_id,
    r.inventory_id,
    r.transfer_request_source_id,

    r.reserved_quantity::BIGINT
        AS recorded_reserved_quantity,

    r.consumed_quantity::BIGINT
        AS recorded_consumed_quantity,

    r.released_quantity::BIGINT
        AS recorded_released_quantity,

    (
        r.reserved_quantity::BIGINT
        - r.consumed_quantity::BIGINT
        - r.released_quantity::BIGINT
    ) AS remaining_reserved_quantity,

    COALESCE(m.journal_reserved_quantity, 0)
        AS journal_reserved_quantity,

    COALESCE(m.journal_consumed_quantity, 0)
        AS journal_consumed_quantity,

    COALESCE(m.journal_released_quantity, 0)
        AS journal_released_quantity,

    (
        r.reserved_quantity >= 0
        AND r.consumed_quantity >= 0
        AND r.released_quantity >= 0

        AND (
            r.consumed_quantity::BIGINT
            + r.released_quantity::BIGINT
        ) <= r.reserved_quantity::BIGINT

        AND r.reserved_quantity::BIGINT
            = COALESCE(m.journal_reserved_quantity, 0)

        AND r.consumed_quantity::BIGINT
            = COALESCE(m.journal_consumed_quantity, 0)

        AND r.released_quantity::BIGINT
            = COALESCE(m.journal_released_quantity, 0)
    ) AS journal_is_valid

FROM inventory_reservations r

LEFT JOIN movement_totals m
    ON m.reservation_id = r.id;


-- =========================================================
-- 2. INDEPENDENT BLOCK JOURNAL RECONCILIATION
-- =========================================================

CREATE OR REPLACE VIEW
    v_inventory_block_accounting
AS
WITH movement_totals AS (
    SELECT
        m.block_id,

        COUNT(*) FILTER (
            WHERE m.movement_type = 'block'
        )::BIGINT AS block_movement_count,

        COALESCE(
            SUM(m.quantity) FILTER (
                WHERE m.movement_type = 'block'
            ),
            0
        )::BIGINT AS journal_blocked_quantity,

        COALESCE(
            SUM(m.quantity) FILTER (
                WHERE m.movement_type = 'unblock'
            ),
            0
        )::BIGINT AS journal_unblocked_quantity

    FROM inventory_block_movements m
    GROUP BY m.block_id
),

block_reconciliation AS (
    SELECT
        b.id AS inventory_block_id,
        b.inventory_id,
        b.operation_key,

        b.initial_quantity::BIGINT
            AS initial_quantity,

        b.unblocked_quantity::BIGINT
            AS unblocked_quantity,

        (
            b.initial_quantity::BIGINT
            - b.unblocked_quantity::BIGINT
        ) AS remaining_blocked_quantity,

        COALESCE(m.block_movement_count, 0)
            AS block_movement_count,

        COALESCE(m.journal_blocked_quantity, 0)
            AS journal_blocked_quantity,

        COALESCE(m.journal_unblocked_quantity, 0)
            AS journal_unblocked_quantity,

        CASE
            WHEN b.initial_quantity <= 0
              OR b.unblocked_quantity < 0
              OR b.unblocked_quantity > b.initial_quantity
                THEN FALSE

            WHEN b.operation_key IS NOT NULL THEN
                COALESCE(m.block_movement_count, 0) = 1

                AND COALESCE(m.journal_blocked_quantity, 0)
                    = b.initial_quantity

                AND COALESCE(m.journal_unblocked_quantity, 0)
                    = b.unblocked_quantity

            ELSE
                COALESCE(m.block_movement_count, 0) <= 1

                AND COALESCE(m.journal_blocked_quantity, 0)
                    <= b.initial_quantity

                AND COALESCE(m.journal_unblocked_quantity, 0)
                    <= b.unblocked_quantity
        END AS journal_is_valid

    FROM inventory_blocks b

    LEFT JOIN movement_totals m
        ON m.block_id = b.id
)

SELECT *
FROM block_reconciliation;


-- =========================================================
-- 3. CLOSURE BLOCK JOURNAL RECONCILIATION
-- =========================================================

CREATE OR REPLACE VIEW
    v_inventory_closure_block_accounting
AS
WITH movement_totals AS (
    SELECT
        m.closure_block_id,

        COALESCE(
            SUM(m.quantity) FILTER (
                WHERE m.movement_type = 'release'
            ),
            0
        )::BIGINT AS journal_released_quantity

    FROM storage_point_closure_block_movements m
    GROUP BY m.closure_block_id
)

SELECT
    b.id AS closure_block_id,
    b.closure_cycle_id,
    b.inventory_id,
    b.storage_point_id,
    b.product_id,

    b.initial_quantity::BIGINT
        AS initial_quantity,

    b.released_quantity::BIGINT
        AS released_quantity,

    (
        b.initial_quantity::BIGINT
        - b.released_quantity::BIGINT
    ) AS remaining_closure_blocked_quantity,

    COALESCE(m.journal_released_quantity, 0)
        AS journal_released_quantity,

    (
        b.initial_quantity > 0
        AND b.released_quantity >= 0
        AND b.released_quantity <= b.initial_quantity

        AND b.released_quantity::BIGINT
            = COALESCE(m.journal_released_quantity, 0)
    ) AS journal_is_valid

FROM storage_point_closure_blocks b

LEFT JOIN movement_totals m
    ON m.closure_block_id = b.id;


-- =========================================================
-- 4. INVENTORY-LEVEL ACCOUNTING RECONCILIATION
-- =========================================================

CREATE OR REPLACE VIEW
    v_inventory_accounting_integrity
AS
WITH reservation_totals AS (
    SELECT
        r.inventory_id,

        COALESCE(
            SUM(r.remaining_reserved_quantity),
            0
        )::BIGINT AS calculated_reserved_quantity,

        COALESCE(
            BOOL_AND(r.journal_is_valid),
            TRUE
        ) AS reservation_journal_is_valid

    FROM v_inventory_reservation_accounting r
    GROUP BY r.inventory_id
),

independent_block_totals AS (
    SELECT
        b.inventory_id,

        COALESCE(
            SUM(b.remaining_blocked_quantity),
            0
        )::BIGINT AS calculated_independent_blocked_quantity,

        COALESCE(
            BOOL_AND(b.journal_is_valid),
            TRUE
        ) AS independent_block_journal_is_valid

    FROM v_inventory_block_accounting b
    GROUP BY b.inventory_id
),

closure_block_totals AS (
    SELECT
        b.inventory_id,

        COALESCE(
            SUM(b.remaining_closure_blocked_quantity),
            0
        )::BIGINT AS calculated_closure_blocked_quantity,

        COALESCE(
            BOOL_AND(b.journal_is_valid),
            TRUE
        ) AS closure_block_journal_is_valid

    FROM v_inventory_closure_block_accounting b
    GROUP BY b.inventory_id
)

SELECT
    i.id AS inventory_id,
    i.storage_point_id,
    i.product_id,

    i.quantity::BIGINT AS physical_quantity,

    i.reserved_quantity::BIGINT
        AS recorded_reserved_quantity,

    COALESCE(rt.calculated_reserved_quantity, 0)
        AS calculated_reserved_quantity,

    (
        i.reserved_quantity::BIGINT
        - COALESCE(rt.calculated_reserved_quantity, 0)
    ) AS reserved_quantity_difference,

    i.blocked_quantity::BIGINT
        AS recorded_independent_blocked_quantity,

    COALESCE(
        ibt.calculated_independent_blocked_quantity,
        0
    ) AS calculated_independent_blocked_quantity,

    (
        i.blocked_quantity::BIGINT
        - COALESCE(
            ibt.calculated_independent_blocked_quantity,
            0
        )
    ) AS independent_blocked_quantity_difference,

    COALESCE(
        cbt.calculated_closure_blocked_quantity,
        0
    ) AS calculated_closure_blocked_quantity,

    COALESCE(
        rt.reservation_journal_is_valid,
        TRUE
    ) AS reservation_journal_is_valid,

    COALESCE(
        ibt.independent_block_journal_is_valid,
        TRUE
    ) AS independent_block_journal_is_valid,

    COALESCE(
        cbt.closure_block_journal_is_valid,
        TRUE
    ) AS closure_block_journal_is_valid,

    (
        i.quantity::BIGINT
        - i.reserved_quantity::BIGINT
        - i.blocked_quantity::BIGINT
        - COALESCE(
            cbt.calculated_closure_blocked_quantity,
            0
        )
    ) AS calculated_effective_available_quantity,

    (
        i.quantity >= 0
        AND i.reserved_quantity >= 0
        AND i.blocked_quantity >= 0

        AND i.reserved_quantity::BIGINT
            = COALESCE(
                rt.calculated_reserved_quantity,
                0
            )

        AND i.blocked_quantity::BIGINT
            = COALESCE(
                ibt.calculated_independent_blocked_quantity,
                0
            )

        AND COALESCE(
            rt.reservation_journal_is_valid,
            TRUE
        )

        AND COALESCE(
            ibt.independent_block_journal_is_valid,
            TRUE
        )

        AND COALESCE(
            cbt.closure_block_journal_is_valid,
            TRUE
        )

        AND (
            i.quantity::BIGINT
            - i.reserved_quantity::BIGINT
            - i.blocked_quantity::BIGINT
            - COALESCE(
                cbt.calculated_closure_blocked_quantity,
                0
            )
        ) >= 0
    ) AS accounting_is_valid

FROM inventory i

LEFT JOIN reservation_totals rt
    ON rt.inventory_id = i.id

LEFT JOIN independent_block_totals ibt
    ON ibt.inventory_id = i.id

LEFT JOIN closure_block_totals cbt
    ON cbt.inventory_id = i.id;


-- =========================================================
-- 5. INVENTORY ACCOUNTING ISSUES
-- =========================================================

CREATE OR REPLACE VIEW
    v_inventory_accounting_issues
AS
SELECT
    a.*,

    ARRAY_REMOVE(
        ARRAY[
            CASE
                WHEN a.reserved_quantity_difference <> 0
                    THEN 'reservation_balance_mismatch'
            END,

            CASE
                WHEN a.independent_blocked_quantity_difference <> 0
                    THEN 'independent_block_balance_mismatch'
            END,

            CASE
                WHEN NOT a.reservation_journal_is_valid
                    THEN 'reservation_journal_mismatch'
            END,

            CASE
                WHEN NOT a.independent_block_journal_is_valid
                    THEN 'independent_block_journal_mismatch'
            END,

            CASE
                WHEN NOT a.closure_block_journal_is_valid
                    THEN 'closure_block_journal_mismatch'
            END,

            CASE
                WHEN a.calculated_effective_available_quantity < 0
                    THEN 'effective_inventory_overcommitted'
            END
        ]::TEXT[],
        NULL
    ) AS issue_codes

FROM v_inventory_accounting_integrity a

WHERE
    NOT a.accounting_is_valid
    OR NOT a.closure_block_journal_is_valid
    OR a.calculated_effective_available_quantity < 0;


-- =========================================================
-- 6. STORAGE POINT ACCOUNTING SUMMARY
-- =========================================================

CREATE OR REPLACE VIEW
    v_storage_point_inventory_accounting_summary
AS
SELECT
    sp.id AS storage_point_id,
    sp.name AS storage_point_name,
    sp.status AS storage_point_status,

    COUNT(a.inventory_id)::BIGINT
        AS inventory_item_count,

    COALESCE(
        SUM(a.physical_quantity),
        0
    )::BIGINT AS physical_quantity,

    COALESCE(
        SUM(a.recorded_reserved_quantity),
        0
    )::BIGINT AS reserved_quantity,

    COALESCE(
        SUM(a.recorded_independent_blocked_quantity),
        0
    )::BIGINT AS independent_blocked_quantity,

    COALESCE(
        SUM(a.calculated_closure_blocked_quantity),
        0
    )::BIGINT AS closure_blocked_quantity,

    COALESCE(
        SUM(a.calculated_effective_available_quantity),
        0
    )::BIGINT AS calculated_effective_available_quantity,

    COUNT(*) FILTER (
        WHERE NOT a.accounting_is_valid
           OR NOT a.closure_block_journal_is_valid
           OR a.calculated_effective_available_quantity < 0
    )::BIGINT AS inventory_items_with_issues

FROM storage_points sp

LEFT JOIN v_inventory_accounting_integrity a
    ON a.storage_point_id = sp.id

GROUP BY
    sp.id,
    sp.name,
    sp.status;


-- =========================================================
-- 7. INDEXES FOR RECONCILIATION
-- =========================================================

CREATE INDEX IF NOT EXISTS
    idx_inventory_reservations_inventory_accounting
ON inventory_reservations (
    inventory_id,
    id
);

CREATE INDEX IF NOT EXISTS
    idx_inventory_blocks_inventory_accounting
ON inventory_blocks (
    inventory_id,
    id
);

CREATE INDEX IF NOT EXISTS
    idx_closure_blocks_inventory_accounting
ON storage_point_closure_blocks (
    inventory_id,
    id
);

CREATE INDEX IF NOT EXISTS
    idx_closure_block_movements_block_accounting
ON storage_point_closure_block_movements (
    closure_block_id,
    movement_type
);


-- =========================================================
-- 8. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regclass(
        'public.inventory_reservations'
    ) IS NULL THEN
        RAISE EXCEPTION
            'INVENTORY_RESERVATIONS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.inventory_reservation_movements'
    ) IS NULL THEN
        RAISE EXCEPTION
            'INVENTORY_RESERVATION_MOVEMENTS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.inventory_blocks'
    ) IS NULL THEN
        RAISE EXCEPTION
            'INVENTORY_BLOCKS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.inventory_block_movements'
    ) IS NULL THEN
        RAISE EXCEPTION
            'INVENTORY_BLOCK_MOVEMENTS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.storage_point_closure_blocks'
    ) IS NULL THEN
        RAISE EXCEPTION
            'STORAGE_POINT_CLOSURE_BLOCKS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.storage_point_closure_block_movements'
    ) IS NULL THEN
        RAISE EXCEPTION
            'STORAGE_POINT_CLOSURE_BLOCK_MOVEMENTS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.v_inventory_accounting_integrity'
    ) IS NULL THEN
        RAISE EXCEPTION
            'INVENTORY_ACCOUNTING_INTEGRITY_VIEW_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.v_inventory_accounting_issues'
    ) IS NULL THEN
        RAISE EXCEPTION
            'INVENTORY_ACCOUNTING_ISSUES_VIEW_NOT_FOUND';
    END IF;
END;
$$;
