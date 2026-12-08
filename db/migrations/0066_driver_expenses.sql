BEGIN;


-- =========================================================
-- 1. PERMISSIONS
-- =========================================================

INSERT INTO permissions (code, name)
VALUES
    (
        'trip_expense_register',
        'Register trip expenses'
    ),
    (
        'trip_expense_view',
        'View trip expenses'
    )
ON CONFLICT (code) DO NOTHING;


-- Managers and administrators can review expenses.
-- The accountant role is included when it exists.

INSERT INTO role_permissions (
    role_id,
    permission_id
)
SELECT
    r.id,
    p.id
FROM roles r
CROSS JOIN permissions p
WHERE r.code IN (
    'manager',
    'admin',
    'superadmin',
    'accountant'
)
AND p.code = 'trip_expense_view'
ON CONFLICT (role_id, permission_id) DO NOTHING;


-- =========================================================
-- 2. TRIP EXPENSES
-- =========================================================

CREATE TABLE trip_expenses (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    trip_id UUID NOT NULL
        REFERENCES trips(id) ON DELETE RESTRICT,

    category TEXT NOT NULL
        CHECK (
            category IN (
                'fuel',
                'toll',
                'parking',
                'lodging',
                'meals',
                'other'
            )
        ),

    amount NUMERIC(14, 2) NOT NULL
        CHECK (amount > 0),

    currency CHAR(3) NOT NULL
        CHECK (currency ~ '^[A-Z]{3}$'),

    description TEXT,

    receipt_storage_key TEXT,

    incurred_at TIMESTAMPTZ NOT NULL,

    registered_by UUID NOT NULL
        REFERENCES users(id) ON DELETE RESTRICT,

    operation_key UUID NOT NULL UNIQUE,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT chk_trip_expense_description
        CHECK (
            description IS NULL
            OR LENGTH(BTRIM(description)) <= 2000
        ),

    CONSTRAINT chk_trip_expense_receipt_key
        CHECK (
            receipt_storage_key IS NULL
            OR (
                LENGTH(BTRIM(receipt_storage_key)) BETWEEN 1 AND 1024
                AND receipt_storage_key = BTRIM(receipt_storage_key)
            )
        ),

    CONSTRAINT chk_trip_expense_incurred_at
        CHECK (incurred_at <= created_at)
);


CREATE INDEX idx_trip_expenses_trip
    ON trip_expenses(trip_id, incurred_at DESC);

CREATE INDEX idx_trip_expenses_registered_by
    ON trip_expenses(registered_by, created_at DESC);

CREATE INDEX idx_trip_expenses_category
    ON trip_expenses(category, incurred_at DESC);


-- =========================================================
-- 3. IMMUTABLE EXPENSE HISTORY
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_trip_expense_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'TRIP_EXPENSE_HISTORY_IMMUTABLE';
END;
$$;


CREATE TRIGGER trg_trip_expenses_immutable
BEFORE UPDATE OR DELETE
ON trip_expenses
FOR EACH ROW
EXECUTE FUNCTION prevent_trip_expense_mutation();


-- =========================================================
-- 4. PERMISSION CHECKS
-- =========================================================

CREATE OR REPLACE FUNCTION user_can_register_trip_expense(
    p_user_id UUID,
    p_trip_id UUID
)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM trips t
        JOIN employees e
            ON e.id = t.driver_id
        JOIN users u
            ON u.id = e.user_id
        WHERE t.id = p_trip_id
          AND u.id = p_user_id
          AND u.is_active = TRUE
          AND u.deleted_at IS NULL
          AND e.is_active = TRUE
    )
    OR EXISTS (
        SELECT 1
        FROM users u
        JOIN user_roles ur
            ON ur.user_id = u.id
        JOIN role_permissions rp
            ON rp.role_id = ur.role_id
        JOIN permissions p
            ON p.id = rp.permission_id
        WHERE u.id = p_user_id
          AND u.is_active = TRUE
          AND u.deleted_at IS NULL
          AND p.code = 'trip_expense_register'
    );
$$;


CREATE OR REPLACE FUNCTION user_can_view_trip_expenses(
    p_user_id UUID
)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM users u
        JOIN user_roles ur
            ON ur.user_id = u.id
        JOIN role_permissions rp
            ON rp.role_id = ur.role_id
        JOIN permissions p
            ON p.id = rp.permission_id
        WHERE u.id = p_user_id
          AND u.is_active = TRUE
          AND u.deleted_at IS NULL
          AND p.code = 'trip_expense_view'
    );
$$;


-- =========================================================
-- 5. REGISTER TRIP EXPENSE
-- =========================================================

CREATE OR REPLACE FUNCTION register_trip_expense(
    p_trip_id UUID,
    p_user_id UUID,
    p_category TEXT,
    p_amount NUMERIC,
    p_currency TEXT,
    p_incurred_at TIMESTAMPTZ,
    p_operation_key UUID,
    p_description TEXT DEFAULT NULL,
    p_receipt_storage_key TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_trip RECORD;
    v_existing RECORD;

    v_expense_id UUID;
    v_currency TEXT;
    v_description TEXT;
    v_receipt_key TEXT;
BEGIN
    -- -----------------------------------------------------
    -- Validate required arguments
    -- -----------------------------------------------------

    IF p_trip_id IS NULL
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'TRIP_EXPENSE_REQUIRED_ARGUMENT_MISSING';
    END IF;

    IF p_category IS NULL
       OR p_category NOT IN (
           'fuel',
           'toll',
           'parking',
           'lodging',
           'meals',
           'other'
       ) THEN
        RAISE EXCEPTION 'INVALID_TRIP_EXPENSE_CATEGORY';
    END IF;

    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'INVALID_TRIP_EXPENSE_AMOUNT';
    END IF;

    IF p_amount <> ROUND(p_amount, 2) THEN
        RAISE EXCEPTION 'TRIP_EXPENSE_AMOUNT_PRECISION_EXCEEDED';
    END IF;

    v_currency := UPPER(BTRIM(p_currency));

    IF v_currency IS NULL
       OR v_currency !~ '^[A-Z]{3}$' THEN
        RAISE EXCEPTION 'INVALID_TRIP_EXPENSE_CURRENCY';
    END IF;

    IF p_incurred_at IS NULL
       OR p_incurred_at > NOW() THEN
        RAISE EXCEPTION 'INVALID_TRIP_EXPENSE_TIMESTAMP';
    END IF;

    v_description := NULLIF(BTRIM(p_description), '');
    v_receipt_key := NULLIF(BTRIM(p_receipt_storage_key), '');

    IF v_description IS NOT NULL
       AND LENGTH(v_description) > 2000 THEN
        RAISE EXCEPTION 'TRIP_EXPENSE_DESCRIPTION_TOO_LONG';
    END IF;

    IF v_receipt_key IS NOT NULL
       AND LENGTH(v_receipt_key) > 1024 THEN
        RAISE EXCEPTION 'TRIP_EXPENSE_RECEIPT_KEY_TOO_LONG';
    END IF;


    -- -----------------------------------------------------
    -- Serialize retries by operation key
    -- -----------------------------------------------------

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    SELECT *
    INTO v_existing
    FROM trip_expenses
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.trip_id <> p_trip_id
           OR v_existing.registered_by <> p_user_id
           OR v_existing.category <> p_category
           OR v_existing.amount <> p_amount
           OR v_existing.currency <> v_currency
           OR v_existing.incurred_at <> p_incurred_at
           OR v_existing.description IS DISTINCT FROM v_description
           OR v_existing.receipt_storage_key
                IS DISTINCT FROM v_receipt_key THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.id;
    END IF;


    -- -----------------------------------------------------
    -- Lock trip before registering expense
    -- -----------------------------------------------------

    SELECT
        id,
        status,
        driver_id,
        actual_departure_at
    INTO v_trip
    FROM trips
    WHERE id = p_trip_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_NOT_FOUND';
    END IF;

    IF v_trip.status NOT IN (
        'ready',
        'in_transit',
        'delivered'
    ) THEN
        RAISE EXCEPTION 'TRIP_EXPENSE_NOT_ALLOWED_IN_CURRENT_STATUS';
    END IF;

    IF v_trip.status IN ('in_transit', 'delivered')
       AND v_trip.actual_departure_at IS NULL THEN
        RAISE EXCEPTION 'TRIP_DEPARTURE_NOT_RECORDED';
    END IF;

    IF v_trip.status = 'ready'
       AND p_incurred_at < v_trip.actual_departure_at
       AND v_trip.actual_departure_at IS NOT NULL THEN
        RAISE EXCEPTION 'INVALID_TRIP_EXPENSE_TIMESTAMP';
    END IF;


    -- -----------------------------------------------------
    -- Validate registered user
    -- -----------------------------------------------------

    IF NOT EXISTS (
        SELECT 1
        FROM users
        WHERE id = p_user_id
          AND is_active = TRUE
          AND deleted_at IS NULL
    ) THEN
        RAISE EXCEPTION 'ACTIVE_USER_REQUIRED';
    END IF;

    IF NOT user_can_register_trip_expense(
        p_user_id,
        p_trip_id
    ) THEN
        RAISE EXCEPTION 'TRIP_EXPENSE_REGISTRATION_FORBIDDEN';
    END IF;


    -- -----------------------------------------------------
    -- Register expense
    -- -----------------------------------------------------

    INSERT INTO trip_expenses (
        trip_id,
        category,
        amount,
        currency,
        description,
        receipt_storage_key,
        incurred_at,
        registered_by,
        operation_key
    )
    VALUES (
        p_trip_id,
        p_category,
        p_amount,
        v_currency,
        v_description,
        v_receipt_key,
        p_incurred_at,
        p_user_id,
        p_operation_key
    )
    RETURNING id
    INTO v_expense_id;


    -- -----------------------------------------------------
    -- Record trip event
    -- -----------------------------------------------------

    INSERT INTO trip_events (
        trip_id,
        event_type,
        description,
        metadata,
        created_by
    )
    VALUES (
        p_trip_id,
        'expense_registered',
        'Trip expense registered',
        JSONB_BUILD_OBJECT(
            'expense_id', v_expense_id,
            'category', p_category,
            'amount', p_amount,
            'currency', v_currency,
            'has_receipt', v_receipt_key IS NOT NULL
        ),
        p_user_id
    );

    RETURN v_expense_id;
END;
$$;


-- =========================================================
-- 6. EXPENSE VISIBILITY VIEW
-- =========================================================

CREATE OR REPLACE VIEW v_trip_expenses AS
SELECT
    te.id AS expense_id,
    te.trip_id,
    t.trip_number,

    t.driver_id,
    te.category,
    te.amount,
    te.currency,
    te.description,

    te.receipt_storage_key,
    te.incurred_at,

    te.registered_by,
    te.created_at

FROM trip_expenses te
JOIN trips t
    ON t.id = te.trip_id;


-- =========================================================
-- 7. FUNCTION PRIVILEGES
-- =========================================================

REVOKE ALL ON FUNCTION
    prevent_trip_expense_mutation()
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    user_can_register_trip_expense(UUID, UUID)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    user_can_view_trip_expenses(UUID)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    register_trip_expense(
        UUID,
        UUID,
        TEXT,
        NUMERIC,
        TEXT,
        TIMESTAMPTZ,
        UUID,
        TEXT,
        TEXT
    )
FROM PUBLIC;


-- =========================================================
-- 8. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regclass('public.trip_expenses') IS NULL THEN
        RAISE EXCEPTION 'TRIP_EXPENSES_TABLE_MISSING';
    END IF;

    IF to_regclass('public.v_trip_expenses') IS NULL THEN
        RAISE EXCEPTION 'TRIP_EXPENSES_VIEW_MISSING';
    END IF;

    IF to_regprocedure(
        'public.register_trip_expense(uuid,uuid,text,numeric,text,timestamptz,uuid,text,text)'
    ) IS NULL THEN
        RAISE EXCEPTION 'REGISTER_TRIP_EXPENSE_FUNCTION_MISSING';
    END IF;
END;
$$;


COMMIT;
