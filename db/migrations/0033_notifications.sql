
BEGIN;

-- =========================================================
-- 1. GRANT INCIDENT MANAGEMENT PERMISSION
-- =========================================================

INSERT INTO role_permissions (
    role_id,
    permission_id
)
SELECT
    r.id,
    p.id
FROM roles r
CROSS JOIN permissions p
WHERE r.code IN ('manager', 'admin', 'superadmin')
  AND p.code = 'trip_incident_manage'
ON CONFLICT (role_id, permission_id) DO NOTHING;


-- =========================================================
-- 2. NOTIFICATIONS
-- =========================================================

CREATE TABLE notifications (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    user_id UUID NOT NULL
        REFERENCES users(id) ON DELETE RESTRICT,

    notification_type TEXT NOT NULL,

    title TEXT NOT NULL,

    message TEXT NOT NULL,

    priority TEXT NOT NULL DEFAULT 'normal',

    reference_type TEXT,

    reference_id UUID,

    deduplication_key TEXT,

    is_read BOOLEAN NOT NULL DEFAULT FALSE,

    read_at TIMESTAMPTZ,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT notifications_type_check
        CHECK (
            notification_type IN (
                'transfer_request_submitted',
                'transfer_request_approved',
                'transfer_request_returned',
                'transfer_request_cancelled',
                'urgent_priority_decision',
                'shipment_created',
                'shipment_status_changed',
                'trip_assigned',
                'trip_route_changed',
                'trip_delayed',
                'trip_incident_reported',
                'shipment_received',
                'inventory_discrepancy',
                'cargo_responsibility_transferred',
                'salvage_request_created',
                'salvage_request_decided',
                'general'
            )
        ),

    CONSTRAINT notifications_priority_check
        CHECK (
            priority IN ('low', 'normal', 'high', 'urgent')
        ),

    CONSTRAINT notifications_title_check
        CHECK (
            LENGTH(BTRIM(title)) BETWEEN 1 AND 200
        ),

    CONSTRAINT notifications_message_check
        CHECK (
            LENGTH(BTRIM(message)) BETWEEN 1 AND 2000
        ),

    CONSTRAINT notifications_reference_type_check
        CHECK (
            reference_type IS NULL
            OR LENGTH(BTRIM(reference_type)) BETWEEN 1 AND 50
        ),

    CONSTRAINT notifications_reference_pair_check
        CHECK (
            (reference_type IS NULL AND reference_id IS NULL)
            OR
            (reference_type IS NOT NULL AND reference_id IS NOT NULL)
        ),

    CONSTRAINT notifications_deduplication_key_check
        CHECK (
            deduplication_key IS NULL
            OR LENGTH(BTRIM(deduplication_key)) BETWEEN 1 AND 200
        ),

    CONSTRAINT notifications_read_state_check
        CHECK (
            (is_read = FALSE AND read_at IS NULL)
            OR
            (is_read = TRUE AND read_at IS NOT NULL)
        ),

    CONSTRAINT notifications_read_after_creation_check
        CHECK (
            read_at IS NULL
            OR read_at >= created_at
        )
);


-- =========================================================
-- 3. INDEXES
-- =========================================================

CREATE INDEX idx_notifications_user_created
    ON notifications(user_id, created_at DESC, id DESC);

CREATE INDEX idx_notifications_user_unread
    ON notifications(user_id, created_at DESC, id DESC)
    WHERE is_read = FALSE;

CREATE INDEX idx_notifications_reference
    ON notifications(reference_type, reference_id)
    WHERE reference_id IS NOT NULL;

CREATE UNIQUE INDEX uq_notifications_user_deduplication
    ON notifications(user_id, deduplication_key)
    WHERE deduplication_key IS NOT NULL;


-- =========================================================
-- 4. CREATE NOTIFICATION
-- =========================================================

CREATE OR REPLACE FUNCTION create_notification(
    p_user_id UUID,
    p_notification_type TEXT,
    p_title TEXT,
    p_message TEXT,
    p_priority TEXT DEFAULT 'normal',
    p_reference_type TEXT DEFAULT NULL,
    p_reference_id UUID DEFAULT NULL,
    p_deduplication_key TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_notification_id UUID;
    v_title TEXT;
    v_message TEXT;
    v_reference_type TEXT;
    v_deduplication_key TEXT;
    v_existing RECORD;
BEGIN
    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'NOTIFICATION_RECIPIENT_REQUIRED';
    END IF;

    IF p_notification_type IS NULL
       OR p_notification_type NOT IN (
           'transfer_request_submitted',
           'transfer_request_approved',
           'transfer_request_returned',
           'transfer_request_cancelled',
           'urgent_priority_decision',
           'shipment_created',
           'shipment_status_changed',
           'trip_assigned',
           'trip_route_changed',
           'trip_delayed',
           'trip_incident_reported',
           'shipment_received',
           'inventory_discrepancy',
           'cargo_responsibility_transferred',
           'salvage_request_created',
           'salvage_request_decided',
           'general'
       ) THEN
        RAISE EXCEPTION 'INVALID_NOTIFICATION_TYPE';
    END IF;

    IF p_priority IS NULL
       OR p_priority NOT IN ('low', 'normal', 'high', 'urgent') THEN
        RAISE EXCEPTION 'INVALID_NOTIFICATION_PRIORITY';
    END IF;

    IF p_title IS NULL
       OR LENGTH(BTRIM(p_title)) NOT BETWEEN 1 AND 200 THEN
        RAISE EXCEPTION 'INVALID_NOTIFICATION_TITLE';
    END IF;

    IF p_message IS NULL
       OR LENGTH(BTRIM(p_message)) NOT BETWEEN 1 AND 2000 THEN
        RAISE EXCEPTION 'INVALID_NOTIFICATION_MESSAGE';
    END IF;

    IF (p_reference_type IS NULL) <> (p_reference_id IS NULL) THEN
        RAISE EXCEPTION 'NOTIFICATION_REFERENCE_MISMATCH';
    END IF;

    IF p_reference_type IS NOT NULL
       AND LENGTH(BTRIM(p_reference_type)) NOT BETWEEN 1 AND 50 THEN
        RAISE EXCEPTION 'INVALID_NOTIFICATION_REFERENCE_TYPE';
    END IF;

    IF p_deduplication_key IS NOT NULL
       AND LENGTH(BTRIM(p_deduplication_key)) NOT BETWEEN 1 AND 200 THEN
        RAISE EXCEPTION 'INVALID_NOTIFICATION_DEDUPLICATION_KEY';
    END IF;

    v_title := BTRIM(p_title);
    v_message := BTRIM(p_message);
    v_reference_type := NULLIF(BTRIM(p_reference_type), '');
    v_deduplication_key := NULLIF(BTRIM(p_deduplication_key), '');

    IF NOT EXISTS (
        SELECT 1
        FROM users
        WHERE id = p_user_id
          AND is_active = TRUE
          AND deleted_at IS NULL
    ) THEN
        RAISE EXCEPTION 'NOTIFICATION_RECIPIENT_UNAVAILABLE';
    END IF;

    -- Serialize attempts using the same recipient and key.
    IF v_deduplication_key IS NOT NULL THEN
        PERFORM pg_advisory_xact_lock(
            hashtextextended(
                p_user_id::TEXT || ':' || v_deduplication_key,
                0
            )
        );

        SELECT *
        INTO v_existing
        FROM notifications
        WHERE user_id = p_user_id
          AND deduplication_key = v_deduplication_key;

        IF FOUND THEN
            IF v_existing.notification_type
                    IS DISTINCT FROM p_notification_type
               OR v_existing.title IS DISTINCT FROM v_title
               OR v_existing.message IS DISTINCT FROM v_message
               OR v_existing.priority IS DISTINCT FROM p_priority
               OR v_existing.reference_type
                    IS DISTINCT FROM v_reference_type
               OR v_existing.reference_id
                    IS DISTINCT FROM p_reference_id THEN
                RAISE EXCEPTION 'NOTIFICATION_DEDUPLICATION_PAYLOAD_MISMATCH';
            END IF;

            RETURN v_existing.id;
        END IF;
    END IF;

    INSERT INTO notifications (
        user_id,
        notification_type,
        title,
        message,
        priority,
        reference_type,
        reference_id,
        deduplication_key
    )
    VALUES (
        p_user_id,
        p_notification_type,
        v_title,
        v_message,
        p_priority,
        v_reference_type,
        p_reference_id,
        v_deduplication_key
    )
    RETURNING id
    INTO v_notification_id;

    RETURN v_notification_id;
END;
$$;


-- =========================================================
-- 5. MARK ONE NOTIFICATION AS READ
-- =========================================================

CREATE OR REPLACE FUNCTION mark_notification_as_read(
    p_notification_id UUID,
    p_user_id UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
AS $$
BEGIN
    IF p_notification_id IS NULL
       OR p_user_id IS NULL THEN
        RAISE EXCEPTION 'NOTIFICATION_PARAMETERS_REQUIRED';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM users
        WHERE id = p_user_id
          AND is_active = TRUE
          AND deleted_at IS NULL
    ) THEN
        RAISE EXCEPTION 'NOTIFICATION_USER_UNAVAILABLE';
    END IF;

    UPDATE notifications
    SET
        is_read = TRUE,
        read_at = NOW()
    WHERE id = p_notification_id
      AND user_id = p_user_id
      AND is_read = FALSE;

    RETURN FOUND;
END;
$$;


-- =========================================================
-- 6. MARK ALL USER NOTIFICATIONS AS READ
-- =========================================================

CREATE OR REPLACE FUNCTION mark_all_notifications_as_read(
    p_user_id UUID
)
RETURNS INTEGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_updated_count INTEGER;
BEGIN
    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'NOTIFICATION_USER_REQUIRED';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM users
        WHERE id = p_user_id
          AND is_active = TRUE
          AND deleted_at IS NULL
    ) THEN
        RAISE EXCEPTION 'NOTIFICATION_USER_UNAVAILABLE';
    END IF;

    UPDATE notifications
    SET
        is_read = TRUE,
        read_at = NOW()
    WHERE user_id = p_user_id
      AND is_read = FALSE;

    GET DIAGNOSTICS v_updated_count = ROW_COUNT;

    RETURN v_updated_count;
END;
$$;


-- =========================================================
-- 7. GET UNREAD NOTIFICATION COUNT
-- =========================================================

CREATE OR REPLACE FUNCTION get_unread_notification_count(
    p_user_id UUID
)
RETURNS BIGINT
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    v_count BIGINT;
BEGIN
    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'NOTIFICATION_USER_REQUIRED';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM users
        WHERE id = p_user_id
          AND is_active = TRUE
          AND deleted_at IS NULL
    ) THEN
        RAISE EXCEPTION 'NOTIFICATION_USER_UNAVAILABLE';
    END IF;

    SELECT COUNT(*)
    INTO v_count
    FROM notifications
    WHERE user_id = p_user_id
      AND is_read = FALSE;

    RETURN v_count;
END;
$$;


-- =========================================================
-- 8. PROTECT NOTIFICATION CONTENT AND READ STATE
-- =========================================================

CREATE OR REPLACE FUNCTION validate_notification_update()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.user_id IS DISTINCT FROM OLD.user_id
       OR NEW.notification_type IS DISTINCT FROM OLD.notification_type
       OR NEW.title IS DISTINCT FROM OLD.title
       OR NEW.message IS DISTINCT FROM OLD.message
       OR NEW.priority IS DISTINCT FROM OLD.priority
       OR NEW.reference_type IS DISTINCT FROM OLD.reference_type
       OR NEW.reference_id IS DISTINCT FROM OLD.reference_id
       OR NEW.deduplication_key IS DISTINCT FROM OLD.deduplication_key
       OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
        RAISE EXCEPTION 'NOTIFICATION_CONTENT_IS_IMMUTABLE';
    END IF;

    -- Read state can only change once: unread -> read.
    IF OLD.is_read = TRUE THEN
        IF NEW.is_read IS DISTINCT FROM TRUE
           OR NEW.read_at IS DISTINCT FROM OLD.read_at THEN
            RAISE EXCEPTION 'NOTIFICATION_READ_STATE_IS_FINAL';
        END IF;

        RETURN NEW;
    END IF;

    IF NEW.is_read IS DISTINCT FROM TRUE THEN
        IF NEW.read_at IS NOT NULL THEN
            RAISE EXCEPTION 'INVALID_NOTIFICATION_READ_STATE';
        END IF;

        RETURN NEW;
    END IF;

    IF NEW.read_at IS NULL
       OR NEW.read_at < OLD.created_at
       OR NEW.read_at > NOW() THEN
        RAISE EXCEPTION 'INVALID_NOTIFICATION_READ_TIMESTAMP';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_notifications_update_guard
BEFORE UPDATE
ON notifications
FOR EACH ROW
EXECUTE FUNCTION validate_notification_update();


-- =========================================================
-- 9. PREVENT NOTIFICATION DELETION
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_notification_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'NOTIFICATION_DELETION_NOT_ALLOWED';
END;
$$;

CREATE TRIGGER trg_notifications_delete_guard
BEFORE DELETE
ON notifications
FOR EACH ROW
EXECUTE FUNCTION prevent_notification_delete();


COMMIT;
