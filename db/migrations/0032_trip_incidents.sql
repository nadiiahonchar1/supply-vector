
BEGIN;

-- =========================================================
-- 1. INCIDENT REPORTING AND MANAGEMENT PERMISSIONS
-- =========================================================

INSERT INTO permissions (code, name)
VALUES
    ('trip_incident_report', 'Report trip incidents'),
    ('trip_incident_manage', 'Manage trip incidents')
ON CONFLICT (code) DO NOTHING;


-- =========================================================
-- 2. TRIP INCIDENTS
-- =========================================================

CREATE TABLE trip_incidents (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    trip_id UUID NOT NULL
        REFERENCES trips(id) ON DELETE RESTRICT,

    reported_by UUID NOT NULL
        REFERENCES users(id) ON DELETE RESTRICT,

    incident_type TEXT NOT NULL
        CHECK (
            incident_type IN (
                'road_obstacle',
                'vehicle_breakdown',
                'accident',
                'delay',
                'route_condition',
                'other'
            )
        ),

    description TEXT NOT NULL
        CHECK (
            LENGTH(BTRIM(description)) BETWEEN 1 AND 2000
        ),

    comment TEXT
        CHECK (
            comment IS NULL
            OR LENGTH(comment) <= 2000
        ),

    occurred_at TIMESTAMPTZ NOT NULL,

    operation_key UUID NOT NULL UNIQUE,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_trip_incidents_trip
    ON trip_incidents(trip_id, occurred_at DESC);

CREATE INDEX idx_trip_incidents_reporter
    ON trip_incidents(reported_by, occurred_at DESC);

CREATE INDEX idx_trip_incidents_type
    ON trip_incidents(incident_type, occurred_at DESC);


-- =========================================================
-- 3. IMMUTABLE INCIDENT HISTORY
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_trip_incident_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'TRIP_INCIDENT_HISTORY_IS_IMMUTABLE';
END;
$$;

CREATE TRIGGER trg_trip_incidents_immutable
BEFORE UPDATE OR DELETE
ON trip_incidents
FOR EACH ROW
EXECUTE FUNCTION prevent_trip_incident_mutation();


-- =========================================================
-- 4. INCIDENT REPORTING AUTHORIZATION
-- =========================================================

CREATE OR REPLACE FUNCTION user_can_report_trip_incident(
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
          AND p.code = 'trip_incident_report'
    );
$$;


-- =========================================================
-- 5. INCIDENT MANAGEMENT RECIPIENTS
-- =========================================================

CREATE OR REPLACE FUNCTION get_trip_incident_manager_ids()
RETURNS TABLE (user_id UUID)
LANGUAGE sql
STABLE
AS $$
    SELECT DISTINCT u.id
    FROM users u
    JOIN user_roles ur
        ON ur.user_id = u.id
    JOIN role_permissions rp
        ON rp.role_id = ur.role_id
    JOIN permissions p
        ON p.id = rp.permission_id
    WHERE u.is_active = TRUE
      AND u.deleted_at IS NULL
      AND p.code = 'trip_incident_manage';
$$;


-- =========================================================
-- 6. NOTIFY DESTINATION RESPONSIBLES
-- =========================================================

CREATE OR REPLACE FUNCTION notify_trip_incident_recipients(
    p_trip_id UUID,
    p_incident_id UUID,
    p_incident_type TEXT,
    p_reported_by UUID
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_trip RECORD;
    v_priority TEXT;
    v_title TEXT;
    v_message TEXT;
    v_recipient RECORD;
BEGIN
    SELECT
        t.id,
        t.trip_number,
        t.status
    INTO v_trip
    FROM trips t
    WHERE t.id = p_trip_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_NOT_FOUND';
    END IF;

    v_priority := CASE
        WHEN p_incident_type = 'accident' THEN 'urgent'
        WHEN p_incident_type IN ('vehicle_breakdown', 'delay') THEN 'high'
        ELSE 'normal'
    END;

    v_title := CASE
        WHEN p_incident_type = 'accident'
            THEN 'Vehicle accident reported'
        WHEN p_incident_type = 'vehicle_breakdown'
            THEN 'Vehicle breakdown reported'
        WHEN p_incident_type = 'delay'
            THEN 'Trip delay reported'
        ELSE 'Trip incident reported'
    END;

    v_message := FORMAT(
        'An incident of type %s was reported for trip %s.',
        p_incident_type,
        v_trip.trip_number
    );

    -- Notify users with incident management permission.
    FOR v_recipient IN
        SELECT user_id
        FROM get_trip_incident_manager_ids()
    LOOP
        PERFORM create_notification(
            v_recipient.user_id,
            'trip_incident_reported',
            v_title,
            v_message,
            v_priority,
            'trip_incident',
            p_incident_id,
            FORMAT('trip-incident:%s:manager:%s',
                p_incident_id,
                v_recipient.user_id
            )
        );
    END LOOP;

    -- Notify active responsible employees of every
    -- destination storage point on this trip.
    FOR v_recipient IN
        SELECT DISTINCT u.id AS user_id
        FROM shipments s
        JOIN storage_point_responsibles spr
            ON spr.storage_point_id = s.destination_storage_point_id
        JOIN employees e
            ON e.id = spr.employee_id
        JOIN users u
            ON u.id = e.user_id
        WHERE s.trip_id = p_trip_id
          AND spr.valid_from <= CURRENT_DATE
          AND (
              spr.valid_until IS NULL
              OR spr.valid_until >= CURRENT_DATE
          )
          AND e.is_active = TRUE
          AND u.is_active = TRUE
          AND u.deleted_at IS NULL
    LOOP
        PERFORM create_notification(
            v_recipient.user_id,
            'trip_incident_reported',
            v_title,
            v_message,
            v_priority,
            'trip_incident',
            p_incident_id,
            FORMAT('trip-incident:%s:destination:%s',
                p_incident_id,
                v_recipient.user_id
            )
        );
    END LOOP;

    -- The reporter does not receive a duplicate notification.
    -- The function deliberately does not notify unrelated users.
END;
$$;


-- =========================================================
-- 7. REGISTER A TRIP INCIDENT
-- =========================================================

CREATE OR REPLACE FUNCTION report_trip_incident(
    p_trip_id UUID,
    p_user_id UUID,
    p_incident_type TEXT,
    p_description TEXT,
    p_operation_key UUID,
    p_comment TEXT DEFAULT NULL,
    p_occurred_at TIMESTAMPTZ DEFAULT NOW()
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_trip RECORD;
    v_existing RECORD;
    v_incident_id UUID;
BEGIN
    -- -----------------------------------------------------
    -- Validate parameters
    -- -----------------------------------------------------

    IF p_trip_id IS NULL
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'INCIDENT_PARAMETERS_REQUIRED';
    END IF;

    IF p_incident_type IS NULL
       OR p_incident_type NOT IN (
           'road_obstacle',
           'vehicle_breakdown',
           'accident',
           'delay',
           'route_condition',
           'other'
       ) THEN
        RAISE EXCEPTION 'INVALID_TRIP_INCIDENT_TYPE';
    END IF;

    IF p_description IS NULL
       OR LENGTH(BTRIM(p_description)) NOT BETWEEN 1 AND 2000 THEN
        RAISE EXCEPTION 'INVALID_TRIP_INCIDENT_DESCRIPTION';
    END IF;

    IF p_comment IS NOT NULL
       AND LENGTH(p_comment) > 2000 THEN
        RAISE EXCEPTION 'TRIP_INCIDENT_COMMENT_TOO_LONG';
    END IF;

    IF p_occurred_at IS NULL
       OR p_occurred_at > NOW() THEN
        RAISE EXCEPTION 'INVALID_TRIP_INCIDENT_TIMESTAMP';
    END IF;


    -- -----------------------------------------------------
    -- Lock trip before processing incident
    -- -----------------------------------------------------

    SELECT
        id,
        trip_number,
        status,
        actual_departure_at
    INTO v_trip
    FROM trips
    WHERE id = p_trip_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_NOT_FOUND';
    END IF;


    -- -----------------------------------------------------
    -- Idempotency
    -- -----------------------------------------------------

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    SELECT *
    INTO v_existing
    FROM trip_incidents
    WHERE operation_key = p_operation_key;

    IF FOUND THEN

        IF v_existing.trip_id IS DISTINCT FROM p_trip_id
           OR v_existing.reported_by IS DISTINCT FROM p_user_id
           OR v_existing.incident_type IS DISTINCT FROM p_incident_type
           OR v_existing.description IS DISTINCT FROM BTRIM(p_description)
           OR v_existing.comment IS DISTINCT FROM NULLIF(BTRIM(p_comment), '')
           OR v_existing.occurred_at IS DISTINCT FROM p_occurred_at THEN

            RAISE EXCEPTION 'OPERATION_KEY_PAYLOAD_MISMATCH';
        END IF;

        RETURN v_existing.id;
    END IF;


    -- -----------------------------------------------------
    -- Validate trip state
    -- -----------------------------------------------------

    IF v_trip.status NOT IN (
        'ready',
        'in_transit',
        'delivered'
    ) THEN
        RAISE EXCEPTION 'TRIP_INCIDENT_NOT_ALLOWED_IN_CURRENT_STATUS';
    END IF;

    IF v_trip.status IN ('in_transit', 'delivered')
       AND v_trip.actual_departure_at IS NULL THEN
        RAISE EXCEPTION 'TRIP_DEPARTURE_NOT_RECORDED';
    END IF;


    -- -----------------------------------------------------
    -- Validate reporter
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

    IF NOT user_can_report_trip_incident(
        p_user_id,
        p_trip_id
    ) THEN
        RAISE EXCEPTION 'PERMISSION_DENIED';
    END IF;


    -- -----------------------------------------------------
    -- Record incident
    -- -----------------------------------------------------

    INSERT INTO trip_incidents (
        trip_id,
        reported_by,
        incident_type,
        description,
        comment,
        occurred_at,
        operation_key
    )
    VALUES (
        p_trip_id,
        p_user_id,
        p_incident_type,
        BTRIM(p_description),
        NULLIF(BTRIM(p_comment), ''),
        p_occurred_at,
        p_operation_key
    )
    RETURNING id
    INTO v_incident_id;


    -- -----------------------------------------------------
    -- Notify relevant users
    -- -----------------------------------------------------

    PERFORM notify_trip_incident_recipients(
        p_trip_id,
        v_incident_id,
        p_incident_type,
        p_user_id
    );

    RETURN v_incident_id;
END;
$$;


-- =========================================================
-- 8. IMMUTABLE INCIDENT NOTIFICATION HISTORY
-- =========================================================

-- Notifications are created in the same transaction as the
-- incident. A failure to notify rolls back the incident too.

COMMIT;
