-- =========================================================
-- 1. PERMISSIONS
-- =========================================================

INSERT INTO permissions (code, name)
VALUES
    (
        'shipment_vip_designate',
        'Designate shipments as VIP'
    ),
    (
        'vip_shipment_tariff_manage',
        'Create VIP shipment tariffs'
    )
ON CONFLICT (code) DO NOTHING;


-- =========================================================
-- 2. IMMUTABLE VIP TARIFF DEFINITIONS
-- =========================================================

CREATE TABLE vip_shipment_tariffs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    tariff_code TEXT NOT NULL,
    name TEXT NOT NULL,
    description TEXT,

    amount NUMERIC(14, 2) NOT NULL
        CHECK (amount >= 0),

    currency CHAR(3) NOT NULL
        CHECK (currency ~ '^[A-Z]{3}$'),

    valid_from TIMESTAMPTZ NOT NULL,
    valid_until TIMESTAMPTZ,

    created_by UUID NOT NULL
        REFERENCES users(id) ON DELETE RESTRICT,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT chk_vip_tariff_code
        CHECK (
            LENGTH(BTRIM(tariff_code)) BETWEEN 2 AND 64
        ),

    CONSTRAINT chk_vip_tariff_name
        CHECK (
            LENGTH(BTRIM(name)) BETWEEN 2 AND 150
        ),

    CONSTRAINT chk_vip_tariff_description
        CHECK (
            description IS NULL
            OR LENGTH(description) <= 2000
        ),

    CONSTRAINT chk_vip_tariff_validity
        CHECK (
            valid_until IS NULL
            OR valid_until > valid_from
        )
);


CREATE INDEX idx_vip_shipment_tariffs_code
    ON vip_shipment_tariffs(tariff_code);

CREATE INDEX idx_vip_shipment_tariffs_validity
    ON vip_shipment_tariffs(valid_from, valid_until);


-- Tariff definitions are versioned by insertion.
-- Existing tariff records cannot be modified or deleted.

CREATE OR REPLACE FUNCTION prevent_vip_tariff_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'VIP_SHIPMENT_TARIFF_IMMUTABLE';
END;
$$;


CREATE TRIGGER trg_vip_shipment_tariffs_immutable
BEFORE UPDATE OR DELETE
ON vip_shipment_tariffs
FOR EACH ROW
EXECUTE FUNCTION prevent_vip_tariff_mutation();


-- =========================================================
-- 3. SHIPMENT VIP FIELDS
-- =========================================================

ALTER TABLE shipments
    ADD COLUMN is_vip BOOLEAN NOT NULL DEFAULT FALSE,
    ADD COLUMN vip_tariff_id UUID,
    ADD COLUMN vip_tariff_amount NUMERIC(14, 2),
    ADD COLUMN vip_tariff_currency CHAR(3),
    ADD COLUMN vip_designation_reason TEXT,
    ADD COLUMN vip_designated_by UUID
        REFERENCES users(id) ON DELETE RESTRICT,
    ADD COLUMN vip_designated_at TIMESTAMPTZ;


ALTER TABLE shipments
    ADD CONSTRAINT fk_shipments_vip_tariff
        FOREIGN KEY (vip_tariff_id)
        REFERENCES vip_shipment_tariffs(id)
        ON DELETE RESTRICT,

    ADD CONSTRAINT chk_shipments_vip_snapshot
        CHECK (
            (
                is_vip = FALSE
                AND vip_tariff_id IS NULL
                AND vip_tariff_amount IS NULL
                AND vip_tariff_currency IS NULL
                AND vip_designation_reason IS NULL
                AND vip_designated_by IS NULL
                AND vip_designated_at IS NULL
            )
            OR
            (
                is_vip = TRUE
                AND vip_tariff_id IS NOT NULL
                AND vip_tariff_amount IS NOT NULL
                AND vip_tariff_amount >= 0
                AND vip_tariff_currency IS NOT NULL
                AND vip_tariff_currency ~ '^[A-Z]{3}$'
                AND vip_designation_reason IS NOT NULL
                AND LENGTH(BTRIM(vip_designation_reason)) > 0
                AND vip_designated_by IS NOT NULL
                AND vip_designated_at IS NOT NULL
            )
        );


CREATE INDEX idx_shipments_vip
    ON shipments(is_vip)
    WHERE is_vip = TRUE;


-- =========================================================
-- 4. VIP DESIGNATION HISTORY
-- =========================================================

CREATE TABLE shipment_vip_designations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    shipment_id UUID NOT NULL
        REFERENCES shipments(id) ON DELETE RESTRICT,

    tariff_id UUID NOT NULL
        REFERENCES vip_shipment_tariffs(id) ON DELETE RESTRICT,

    tariff_amount NUMERIC(14, 2) NOT NULL
        CHECK (tariff_amount >= 0),

    tariff_currency CHAR(3) NOT NULL
        CHECK (tariff_currency ~ '^[A-Z]{3}$'),

    reason TEXT NOT NULL
        CHECK (
            LENGTH(BTRIM(reason)) BETWEEN 1 AND 2000
        ),

    designated_by UUID NOT NULL
        REFERENCES users(id) ON DELETE RESTRICT,

    operation_key UUID NOT NULL UNIQUE,

    designated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT uq_shipment_vip_designation
        UNIQUE (shipment_id)
);


CREATE INDEX idx_shipment_vip_designations_shipment
    ON shipment_vip_designations(shipment_id);


CREATE OR REPLACE FUNCTION prevent_shipment_vip_history_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'SHIPMENT_VIP_HISTORY_IMMUTABLE';
END;
$$;


CREATE TRIGGER trg_shipment_vip_designations_immutable
BEFORE UPDATE OR DELETE
ON shipment_vip_designations
FOR EACH ROW
EXECUTE FUNCTION prevent_shipment_vip_history_mutation();


-- =========================================================
-- 5. PERMISSION CHECKS
-- =========================================================

CREATE OR REPLACE FUNCTION user_can_manage_vip_tariffs(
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
          AND p.code = 'vip_shipment_tariff_manage'
    );
$$;


CREATE OR REPLACE FUNCTION user_can_designate_vip_shipment(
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
          AND p.code = 'shipment_vip_designate'
    );
$$;


-- =========================================================
-- 6. CREATE A NEW TARIFF VERSION
-- =========================================================

CREATE OR REPLACE FUNCTION create_vip_shipment_tariff(
    p_tariff_code TEXT,
    p_name TEXT,
    p_amount NUMERIC,
    p_currency TEXT,
    p_valid_from TIMESTAMPTZ,
    p_user_id UUID,
    p_description TEXT DEFAULT NULL,
    p_valid_until TIMESTAMPTZ DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_tariff_id UUID;
    v_code TEXT;
    v_name TEXT;
    v_currency TEXT;
    v_description TEXT;
BEGIN
    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'VIP_TARIFF_CREATOR_REQUIRED';
    END IF;

    IF NOT user_can_manage_vip_tariffs(p_user_id) THEN
        RAISE EXCEPTION 'VIP_TARIFF_MANAGEMENT_FORBIDDEN';
    END IF;

    v_code := NULLIF(BTRIM(p_tariff_code), '');
    v_name := NULLIF(BTRIM(p_name), '');
    v_currency := UPPER(BTRIM(p_currency));
    v_description := NULLIF(BTRIM(p_description), '');

    IF v_code IS NULL
       OR LENGTH(v_code) > 64 THEN
        RAISE EXCEPTION 'INVALID_VIP_TARIFF_CODE';
    END IF;

    IF v_name IS NULL
       OR LENGTH(v_name) > 150 THEN
        RAISE EXCEPTION 'INVALID_VIP_TARIFF_NAME';
    END IF;

    IF p_amount IS NULL OR p_amount < 0 THEN
        RAISE EXCEPTION 'INVALID_VIP_TARIFF_AMOUNT';
    END IF;

    IF v_currency IS NULL
       OR v_currency !~ '^[A-Z]{3}$' THEN
        RAISE EXCEPTION 'INVALID_VIP_TARIFF_CURRENCY';
    END IF;

    IF p_valid_from IS NULL THEN
        RAISE EXCEPTION 'VIP_TARIFF_VALID_FROM_REQUIRED';
    END IF;

    IF p_valid_until IS NOT NULL
       AND p_valid_until <= p_valid_from THEN
        RAISE EXCEPTION 'INVALID_VIP_TARIFF_VALIDITY';
    END IF;

    IF v_description IS NOT NULL
       AND LENGTH(v_description) > 2000 THEN
        RAISE EXCEPTION 'VIP_TARIFF_DESCRIPTION_TOO_LONG';
    END IF;

    INSERT INTO vip_shipment_tariffs (
        tariff_code,
        name,
        description,
        amount,
        currency,
        valid_from,
        valid_until,
        created_by
    )
    VALUES (
        v_code,
        v_name,
        v_description,
        p_amount,
        v_currency,
        p_valid_from,
        p_valid_until,
        p_user_id
    )
    RETURNING id INTO v_tariff_id;

    RETURN v_tariff_id;
END;
$$;


-- =========================================================
-- 7. DESIGNATE A SHIPMENT AS VIP
-- =========================================================

CREATE OR REPLACE FUNCTION designate_shipment_vip(
    p_shipment_id UUID,
    p_tariff_id UUID,
    p_user_id UUID,
    p_reason TEXT,
    p_operation_key UUID
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_shipment RECORD;
    v_tariff RECORD;
    v_existing RECORD;

    v_designation_id UUID;
    v_reason TEXT;
BEGIN
    IF p_shipment_id IS NULL
       OR p_tariff_id IS NULL
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'VIP_DESIGNATION_ARGUMENT_MISSING';
    END IF;

    v_reason := NULLIF(BTRIM(p_reason), '');

    IF v_reason IS NULL
       OR LENGTH(v_reason) > 2000 THEN
        RAISE EXCEPTION 'VIP_DESIGNATION_REASON_REQUIRED';
    END IF;

    -- Serialize retries using the operation key.
    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    SELECT *
    INTO v_existing
    FROM shipment_vip_designations
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.shipment_id <> p_shipment_id
           OR v_existing.tariff_id <> p_tariff_id
           OR v_existing.designated_by <> p_user_id
           OR v_existing.reason <> v_reason THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.id;
    END IF;

    IF NOT user_can_designate_vip_shipment(p_user_id) THEN
        RAISE EXCEPTION 'VIP_SHIPMENT_DESIGNATION_FORBIDDEN';
    END IF;

    -- Lock shipment before reading and applying its tariff.
    SELECT *
    INTO v_shipment
    FROM shipments
    WHERE id = p_shipment_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_NOT_FOUND';
    END IF;

    IF v_shipment.is_vip THEN
        RAISE EXCEPTION 'SHIPMENT_ALREADY_VIP';
    END IF;

    -- VIP designation must happen before dispatch.
    IF v_shipment.status <> 'pending'
       OR v_shipment.departed_at IS NOT NULL THEN
        RAISE EXCEPTION 'VIP_DESIGNATION_NOT_ALLOWED_AFTER_DEPARTURE';
    END IF;

    SELECT *
    INTO v_tariff
    FROM vip_shipment_tariffs
    WHERE id = p_tariff_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'VIP_SHIPMENT_TARIFF_NOT_FOUND';
    END IF;

    IF v_tariff.valid_from > NOW()
       OR (
           v_tariff.valid_until IS NOT NULL
           AND v_tariff.valid_until <= NOW()
       ) THEN
        RAISE EXCEPTION 'VIP_SHIPMENT_TARIFF_NOT_CURRENTLY_VALID';
    END IF;

    INSERT INTO shipment_vip_designations (
        shipment_id,
        tariff_id,
        tariff_amount,
        tariff_currency,
        reason,
        designated_by,
        operation_key
    )
    VALUES (
        p_shipment_id,
        p_tariff_id,
        v_tariff.amount,
        v_tariff.currency,
        v_reason,
        p_user_id,
        p_operation_key
    )
    RETURNING id INTO v_designation_id;

    UPDATE shipments
    SET
        is_vip = TRUE,
        vip_tariff_id = v_tariff.id,
        vip_tariff_amount = v_tariff.amount,
        vip_tariff_currency = v_tariff.currency,
        vip_designation_reason = v_reason,
        vip_designated_by = p_user_id,
        vip_designated_at = NOW(),
        updated_at = NOW()
    WHERE id = p_shipment_id;

    RETURN v_designation_id;
END;
$$;


-- =========================================================
-- 8. READ-ONLY VIP SHIPMENT VIEW
-- =========================================================

CREATE OR REPLACE VIEW v_vip_shipments AS
SELECT
    s.id AS shipment_id,
    s.shipment_number,
    s.transfer_request_id,
    s.source_storage_point_id,
    s.destination_storage_point_id,
    s.status,

    s.vip_tariff_id,
    t.tariff_code,
    t.name AS tariff_name,

    s.vip_tariff_amount,
    s.vip_tariff_currency,

    s.vip_designation_reason,
    s.vip_designated_by,
    s.vip_designated_at,

    s.created_at,
    s.updated_at

FROM shipments s
JOIN vip_shipment_tariffs t
    ON t.id = s.vip_tariff_id
WHERE s.is_vip = TRUE;


-- =========================================================
-- 9. FUNCTION PRIVILEGES
-- =========================================================

REVOKE ALL ON FUNCTION
    prevent_vip_tariff_mutation()
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    prevent_shipment_vip_history_mutation()
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    user_can_manage_vip_tariffs(UUID)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    user_can_designate_vip_shipment(UUID)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    create_vip_shipment_tariff(
        TEXT,
        TEXT,
        NUMERIC,
        TEXT,
        TIMESTAMPTZ,
        UUID,
        TEXT,
        TIMESTAMPTZ
    )
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    designate_shipment_vip(UUID, UUID, UUID, TEXT, UUID)
FROM PUBLIC;


-- =========================================================
-- 10. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regclass('public.vip_shipment_tariffs') IS NULL THEN
        RAISE EXCEPTION 'VIP_SHIPMENT_TARIFFS_TABLE_MISSING';
    END IF;

    IF to_regclass('public.shipment_vip_designations') IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_VIP_DESIGNATIONS_TABLE_MISSING';
    END IF;

    IF to_regclass('public.v_vip_shipments') IS NULL THEN
        RAISE EXCEPTION 'VIP_SHIPMENTS_VIEW_MISSING';
    END IF;

    IF to_regprocedure(
        'public.create_vip_shipment_tariff(text,text,numeric,text,timestamptz,uuid,text,timestamptz)'
    ) IS NULL THEN
        RAISE EXCEPTION 'CREATE_VIP_SHIPMENT_TARIFF_FUNCTION_MISSING';
    END IF;

    IF to_regprocedure(
        'public.designate_shipment_vip(uuid,uuid,uuid,text,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION 'DESIGNATE_SHIPMENT_VIP_FUNCTION_MISSING';
    END IF;
END;
$$;
