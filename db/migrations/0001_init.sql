CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE EXTENSION IF NOT EXISTS btree_gist;

-- =====================================================
-- 1. USERS
-- =====================================================

CREATE TABLE users (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    email TEXT NOT NULL,
    password_hash TEXT NOT NULL,

    first_name TEXT NOT NULL,
    last_name TEXT NOT NULL,

    is_active BOOLEAN NOT NULL DEFAULT TRUE,

    last_login_at TIMESTAMPTZ,

    created_by UUID
        REFERENCES users(id) ON DELETE RESTRICT,

    deleted_by UUID
        REFERENCES users(id) ON DELETE RESTRICT,

    deleted_at TIMESTAMPTZ,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT chk_users_deleted_at
        CHECK (deleted_at IS NULL OR is_active = FALSE)
);

CREATE UNIQUE INDEX idx_users_email_lower
    ON users (LOWER(email));


-- =====================================================
-- 2. ROLES
-- =====================================================

CREATE TABLE roles (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    code TEXT NOT NULL UNIQUE,
    name TEXT NOT NULL,
    hierarchy_level SMALLINT NOT NULL,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT chk_roles_hierarchy_level
        CHECK (hierarchy_level BETWEEN 1 AND 4)
);

INSERT INTO roles (code, name, hierarchy_level)
VALUES
    ('operator', 'Operator', 1),
    ('manager', 'Manager', 2),
    ('admin', 'Admin', 3),
    ('superadmin', 'Superadmin', 4);


-- =====================================================
-- 3. PERMISSIONS
-- =====================================================

CREATE TABLE permissions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    code TEXT NOT NULL UNIQUE,
    name TEXT NOT NULL,
    description TEXT,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);


-- =====================================================
-- 4. USER ROLES
-- =====================================================

CREATE TABLE user_roles (
    user_id UUID NOT NULL
        REFERENCES users(id) ON DELETE RESTRICT,

    role_id UUID NOT NULL
        REFERENCES roles(id) ON DELETE RESTRICT,

    assigned_by UUID
        REFERENCES users(id) ON DELETE RESTRICT,

    assigned_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    PRIMARY KEY (user_id, role_id)
);

CREATE INDEX idx_user_roles_role
    ON user_roles(role_id);


-- =====================================================
-- 5. ROLE PERMISSIONS
-- =====================================================

CREATE TABLE role_permissions (
    role_id UUID NOT NULL
        REFERENCES roles(id) ON DELETE RESTRICT,

    permission_id UUID NOT NULL
        REFERENCES permissions(id) ON DELETE RESTRICT,

    granted_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    PRIMARY KEY (role_id, permission_id)
);

CREATE INDEX idx_role_permissions_permission
    ON role_permissions(permission_id);


-- =====================================================
-- 6. AUTHENTICATION SESSIONS
-- =====================================================

CREATE TABLE sessions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    user_id UUID NOT NULL
        REFERENCES users(id) ON DELETE RESTRICT,

    token TEXT NOT NULL UNIQUE,
    expires_at TIMESTAMPTZ NOT NULL,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_used_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_sessions_user_id
    ON sessions(user_id);

CREATE INDEX idx_sessions_expires_at
    ON sessions(expires_at);


-- =====================================================
-- 7. PASSWORD RESETS
-- =====================================================

CREATE TABLE password_resets (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    user_id UUID NOT NULL
        REFERENCES users(id) ON DELETE RESTRICT,

    token TEXT NOT NULL UNIQUE,
    expires_at TIMESTAMPTZ NOT NULL,
    used_at TIMESTAMPTZ,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE UNIQUE INDEX idx_password_resets_active_user
    ON password_resets(user_id)
    WHERE used_at IS NULL;


-- =====================================================
-- 8. PASSWORD HISTORY
-- =====================================================

CREATE TABLE password_history (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    user_id UUID NOT NULL
        REFERENCES users(id) ON DELETE RESTRICT,

    password_hash TEXT NOT NULL,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_password_history_user
    ON password_history(user_id, created_at DESC);


-- =====================================================
-- 9. EMPLOYEES
-- =====================================================

CREATE TABLE employees (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    user_id UUID UNIQUE
        REFERENCES users(id) ON DELETE RESTRICT,

    first_name TEXT NOT NULL,
    last_name TEXT NOT NULL,

    phone TEXT,

    is_active BOOLEAN NOT NULL DEFAULT TRUE,

    created_by UUID
        REFERENCES users(id) ON DELETE RESTRICT,

    updated_by UUID
        REFERENCES users(id) ON DELETE RESTRICT,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_employees_active
    ON employees(is_active);

CREATE INDEX idx_employees_user
    ON employees(user_id);


-- =====================================================
-- 10. STORAGE POINTS
-- =====================================================

CREATE TABLE storage_points (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    name TEXT NOT NULL,
    city TEXT NOT NULL,
    address TEXT NOT NULL,

    latitude NUMERIC(10, 7),
    longitude NUMERIC(10, 7),

    status TEXT NOT NULL DEFAULT 'active',

    created_by UUID
        REFERENCES users(id) ON DELETE RESTRICT,

    updated_by UUID
        REFERENCES users(id) ON DELETE RESTRICT,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT chk_storage_points_status
        CHECK (
            status IN (
                'active',
                'unavailable',
                'closed'
            )
        ),

    CONSTRAINT chk_storage_points_latitude
        CHECK (
            latitude IS NULL
            OR latitude BETWEEN -90 AND 90
        ),

    CONSTRAINT chk_storage_points_longitude
        CHECK (
            longitude IS NULL
            OR longitude BETWEEN -180 AND 180
        ),

    CONSTRAINT chk_storage_points_coordinates_pair
        CHECK (
            (latitude IS NULL AND longitude IS NULL)
            OR
            (latitude IS NOT NULL AND longitude IS NOT NULL)
        ),

    CONSTRAINT uq_storage_points_location
        UNIQUE (name, city, address)
);

CREATE INDEX idx_storage_points_status
    ON storage_points(status);

CREATE INDEX idx_storage_points_city
    ON storage_points(city);


-- =====================================================
-- 11. STORAGE POINT RESPONSIBLES
-- =====================================================

CREATE TABLE storage_point_responsibles (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    storage_point_id UUID NOT NULL
        REFERENCES storage_points(id) ON DELETE RESTRICT,

    employee_id UUID NOT NULL
        REFERENCES employees(id) ON DELETE RESTRICT,

    valid_from DATE NOT NULL DEFAULT CURRENT_DATE,
    valid_until DATE,

    assigned_by UUID
        REFERENCES users(id) ON DELETE RESTRICT,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT chk_storage_responsible_dates
        CHECK (
            valid_until IS NULL
            OR valid_until >= valid_from
        ),

    CONSTRAINT ex_storage_point_responsible_periods
        EXCLUDE USING gist (
            storage_point_id WITH =,
            employee_id WITH =,
            daterange(valid_from, valid_until, '[]') WITH &&
        )
);

CREATE INDEX idx_storage_responsibles_point
    ON storage_point_responsibles(storage_point_id);

CREATE INDEX idx_storage_responsibles_employee
    ON storage_point_responsibles(employee_id);

CREATE INDEX idx_storage_responsibles_active
    ON storage_point_responsibles(
        storage_point_id,
        valid_from,
        valid_until
    );


-- =====================================================
-- 12. PRODUCTS
-- =====================================================

CREATE TABLE products (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    sku TEXT NOT NULL UNIQUE,
    name TEXT NOT NULL,
    description TEXT,

    weight_kg NUMERIC(12, 3),
    volume_m3 NUMERIC(12, 6),

    is_active BOOLEAN NOT NULL DEFAULT TRUE,

    created_by UUID
        REFERENCES users(id) ON DELETE RESTRICT,

    updated_by UUID
        REFERENCES users(id) ON DELETE RESTRICT,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT chk_products_weight
        CHECK (
            weight_kg IS NULL
            OR weight_kg >= 0
        ),

    CONSTRAINT chk_products_volume
        CHECK (
            volume_m3 IS NULL
            OR volume_m3 >= 0
        )
);

CREATE INDEX idx_products_name
    ON products(name);

CREATE INDEX idx_products_active
    ON products(is_active);


-- =====================================================
-- 13. AUDIT LOGS
-- =====================================================

CREATE TABLE audit_logs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    user_id UUID
        REFERENCES users(id) ON DELETE SET NULL,

    action TEXT NOT NULL,
    entity_type TEXT NOT NULL,
    entity_id UUID,

    old_values JSONB,
    new_values JSONB,
    metadata JSONB,

    ip_address INET,
    user_agent TEXT,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_audit_logs_user
    ON audit_logs(user_id);

CREATE INDEX idx_audit_logs_entity
    ON audit_logs(entity_type, entity_id);

CREATE INDEX idx_audit_logs_created_at
    ON audit_logs(created_at DESC);


-- =====================================================
-- 14. PREVENT PHYSICAL DELETION OF CORE ENTITIES
-- =====================================================

CREATE OR REPLACE FUNCTION prevent_core_entity_deletion()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION
        'CORE_ENTITY_DELETION_NOT_ALLOWED: %',
        TG_TABLE_NAME;
END;
$$;

CREATE TRIGGER trg_users_prevent_delete
BEFORE DELETE ON users
FOR EACH ROW
EXECUTE FUNCTION prevent_core_entity_deletion();

CREATE TRIGGER trg_employees_prevent_delete
BEFORE DELETE ON employees
FOR EACH ROW
EXECUTE FUNCTION prevent_core_entity_deletion();

CREATE TRIGGER trg_storage_points_prevent_delete
BEFORE DELETE ON storage_points
FOR EACH ROW
EXECUTE FUNCTION prevent_core_entity_deletion();

CREATE TRIGGER trg_products_prevent_delete
BEFORE DELETE ON products
FOR EACH ROW
EXECUTE FUNCTION prevent_core_entity_deletion();