BEGIN;


-- =========================================================
-- 1. NOTIFICATION EVENT KEYS
-- =========================================================

CREATE TABLE trip_route_deviation_notification_events (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    deviation_id UUID NOT NULL,

    trip_id UUID NOT NULL,

    event_type TEXT NOT NULL
        CHECK (
            event_type IN ('started', 'ended')
        ),

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_route_deviation_notification_event
        FOREIGN KEY (deviation_id, trip_id)
        REFERENCES trip_route_deviations(id, trip_id)
        ON DELETE RESTRICT,

    CONSTRAINT uq_route_deviation_notification_event
        UNIQUE (deviation_id, event_type)
);


-- =========================================================
-- 2. NOTIFICATION RECIPIENT RESOLUTION
-- =========================================================

CREATE OR REPLACE FUNCTION get_trip_route_deviation_recipients(
    p_trip_id UUID
)
RETURNS TABLE (
    user_id UUID
)
LANGUAGE SQL
STABLE
AS $$
    SELECT DISTINCT recipient.user_id
    FROM (
        -- Assigned driver.
        SELECT employee.user_id
        FROM trips trip
        JOIN employees employee
            ON employee.id = trip.driver_id
        WHERE trip.id = p_trip_id
          AND employee.is_active = TRUE
          AND employee.user_id IS NOT NULL

        UNION

        -- Users with logistics management permissions.
        SELECT user_role.user_id
        FROM user_roles user_role
        JOIN role_permissions role_permission
            ON role_permission.role_id = user_role.role_id
        JOIN permissions permission
            ON permission.id = role_permission.permission_id
        JOIN users app_user
            ON app_user.id = user_role.user_id
        WHERE app_user.is_active = TRUE
          AND app_user.deleted_at IS NULL
          AND permission.code IN (
              'trip_update',
              'trip_route_deviation_manage'
          )
    ) recipient
    WHERE recipient.user_id IS NOT NULL;
$$;


-- =========================================================
-- 3. CREATE NOTIFICATIONS
-- =========================================================

CREATE OR REPLACE FUNCTION notify_trip_route_deviation_event()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_title TEXT;
    v_message TEXT;
    v_notification_type TEXT;
    v_recipient RECORD;
BEGIN
    IF NEW.event_type = 'started' THEN
        v_title := 'Trip route deviation started';
        v_message :=
            'A route deviation has been reported for trip '
            || NEW.trip_id::TEXT || '.';

        v_notification_type := 'trip_route_deviation_started';

    ELSE
        v_title := 'Trip route deviation ended';
        v_message :=
            'A route deviation has been closed for trip '
            || NEW.trip_id::TEXT || '.';

        v_notification_type := 'trip_route_deviation_ended';
    END IF;


    FOR v_recipient IN
        SELECT user_id
        FROM get_trip_route_deviation_recipients(
            NEW.trip_id
        )
    LOOP

        INSERT INTO notifications (
            user_id,
            notification_type,
            title,
            message,
            reference_type,
            reference_id,
            created_at
        )
        VALUES (
            v_recipient.user_id,
            v_notification_type,
            v_title,
            v_message,
            'trip_route_deviation',
            NEW.deviation_id,
            NOW()
        )
        ON CONFLICT DO NOTHING;

    END LOOP;


    RETURN NEW;
END;
$$;


CREATE TRIGGER trg_notify_trip_route_deviation_event
AFTER INSERT
ON trip_route_deviation_notification_events
FOR EACH ROW
EXECUTE FUNCTION notify_trip_route_deviation_event();


-- =========================================================
-- 4. REGISTER NOTIFICATION EVENTS
-- =========================================================

CREATE OR REPLACE FUNCTION register_trip_route_deviation_notification()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    INSERT INTO trip_route_deviation_notification_events (
        deviation_id,
        trip_id,
        event_type
    )
    VALUES (
        NEW.deviation_id,
        NEW.trip_id,
        NEW.event_type
    )
    ON CONFLICT (deviation_id, event_type)
    DO NOTHING;

    RETURN NEW;
END;
$$;


CREATE TRIGGER trg_register_route_deviation_notification
AFTER INSERT
ON trip_route_deviation_events
FOR EACH ROW
EXECUTE FUNCTION register_trip_route_deviation_notification();


-- =========================================================
-- 5. PREVENT NOTIFICATION EVENT MUTATION
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_route_deviation_notification_event_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION
        'ROUTE_DEVIATION_NOTIFICATION_EVENTS_ARE_IMMUTABLE';
END;
$$;


CREATE TRIGGER trg_route_deviation_notification_events_immutable
BEFORE UPDATE OR DELETE
ON trip_route_deviation_notification_events
FOR EACH ROW
EXECUTE FUNCTION
    prevent_route_deviation_notification_event_mutation();


-- =========================================================
-- 6. NOTIFICATION DELIVERY STATUS VIEW
-- =========================================================

CREATE OR REPLACE VIEW v_trip_route_deviation_notification_events AS
SELECT
    event.id AS event_id,
    event.deviation_id,
    event.trip_id,
    event.event_type,
    event.created_at,

    COUNT(notification.id)::INTEGER
        AS notifications_created

FROM trip_route_deviation_notification_events event

LEFT JOIN notifications notification
    ON notification.reference_type = 'trip_route_deviation'
   AND notification.reference_id = event.deviation_id
   AND notification.notification_type = CASE
       WHEN event.event_type = 'started'
           THEN 'trip_route_deviation_started'
       ELSE 'trip_route_deviation_ended'
   END

GROUP BY
    event.id,
    event.deviation_id,
    event.trip_id,
    event.event_type,
    event.created_at;


-- =========================================================
-- 7. PRIVILEGES
-- =========================================================

REVOKE ALL ON FUNCTION
    get_trip_route_deviation_recipients(UUID)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    notify_trip_route_deviation_event()
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    register_trip_route_deviation_notification()
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    prevent_route_deviation_notification_event_mutation()
FROM PUBLIC;


-- =========================================================
-- 8. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regclass(
        'public.notifications'
    ) IS NULL THEN
        RAISE EXCEPTION 'NOTIFICATIONS_TABLE_MISSING';
    END IF;

    IF to_regclass(
        'public.trip_route_deviation_events'
    ) IS NULL THEN
        RAISE EXCEPTION 'ROUTE_DEVIATION_EVENTS_TABLE_MISSING';
    END IF;

    IF to_regclass(
        'public.trip_route_deviation_notification_events'
    ) IS NULL THEN
        RAISE EXCEPTION
            'ROUTE_DEVIATION_NOTIFICATION_EVENTS_TABLE_MISSING';
    END IF;

    IF to_regclass(
        'public.v_trip_route_deviation_notification_events'
    ) IS NULL THEN
        RAISE EXCEPTION
            'ROUTE_DEVIATION_NOTIFICATION_VIEW_MISSING';
    END IF;
END;
$$;


COMMIT;
