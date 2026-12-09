
BEGIN;

-- =========================================================
-- 1. EXPENSE TOTALS BY TRIP AND CURRENCY
-- =========================================================

CREATE OR REPLACE VIEW v_trip_expense_totals AS
SELECT
    te.trip_id,
    t.trip_number,
    t.driver_id,
    t.status AS trip_status,

    te.currency,

    COUNT(*) AS expense_count,
    SUM(te.amount) AS total_amount,

    MIN(te.incurred_at) AS first_expense_at,
    MAX(te.incurred_at) AS last_expense_at

FROM trip_expenses te

JOIN trips t
    ON t.id = te.trip_id

GROUP BY
    te.trip_id,
    t.trip_number,
    t.driver_id,
    t.status,
    te.currency;


-- =========================================================
-- 2. EXPENSE BREAKDOWN BY CATEGORY
-- =========================================================

CREATE OR REPLACE VIEW v_trip_expense_category_totals AS
SELECT
    te.trip_id,
    t.trip_number,
    t.driver_id,

    te.currency,
    te.category,

    COUNT(*) AS expense_count,
    SUM(te.amount) AS total_amount,

    MIN(te.incurred_at) AS first_expense_at,
    MAX(te.incurred_at) AS last_expense_at

FROM trip_expenses te

JOIN trips t
    ON t.id = te.trip_id

GROUP BY
    te.trip_id,
    t.trip_number,
    t.driver_id,
    te.currency,
    te.category;


-- =========================================================
-- 3. MONTHLY EXPENSE REPORT
-- =========================================================

CREATE OR REPLACE VIEW v_trip_expense_monthly_report AS
SELECT
    DATE_TRUNC(
        'month',
        te.incurred_at
    ) AS expense_month,

    te.currency,
    te.category,

    COUNT(*) AS expense_count,
    COUNT(DISTINCT te.trip_id) AS trip_count,

    SUM(te.amount) AS total_amount,
    AVG(te.amount) AS average_expense_amount,

    MIN(te.amount) AS minimum_expense_amount,
    MAX(te.amount) AS maximum_expense_amount

FROM trip_expenses te

GROUP BY
    DATE_TRUNC('month', te.incurred_at),
    te.currency,
    te.category;


-- =========================================================
-- 4. DRIVER EXPENSE REPORT
-- =========================================================

CREATE OR REPLACE VIEW v_driver_expense_report AS
SELECT
    t.driver_id,

    te.currency,

    COUNT(*) AS expense_count,
    COUNT(DISTINCT te.trip_id) AS trip_count,

    SUM(te.amount) AS total_amount,
    AVG(te.amount) AS average_expense_amount,

    MIN(te.incurred_at) AS first_expense_at,
    MAX(te.incurred_at) AS last_expense_at

FROM trip_expenses te

JOIN trips t
    ON t.id = te.trip_id

WHERE t.driver_id IS NOT NULL

GROUP BY
    t.driver_id,
    te.currency;


-- =========================================================
-- 5. MONTHLY DRIVER EXPENSE REPORT
-- =========================================================

CREATE OR REPLACE VIEW v_driver_expense_monthly_report AS
SELECT
    t.driver_id,

    DATE_TRUNC(
        'month',
        te.incurred_at
    ) AS expense_month,

    te.currency,

    COUNT(*) AS expense_count,
    COUNT(DISTINCT te.trip_id) AS trip_count,

    SUM(te.amount) AS total_amount

FROM trip_expenses te

JOIN trips t
    ON t.id = te.trip_id

WHERE t.driver_id IS NOT NULL

GROUP BY
    t.driver_id,
    DATE_TRUNC('month', te.incurred_at),
    te.currency;


-- =========================================================
-- 6. VERIFY REPORTING OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regclass('public.v_trip_expense_totals') IS NULL
       OR to_regclass('public.v_trip_expense_category_totals') IS NULL
       OR to_regclass('public.v_trip_expense_monthly_report') IS NULL
       OR to_regclass('public.v_driver_expense_report') IS NULL
       OR to_regclass('public.v_driver_expense_monthly_report') IS NULL
    THEN
        RAISE EXCEPTION 'TRIP_EXPENSE_REPORTING_VIEWS_MISSING';
    END IF;
END;
$$;

COMMIT;
