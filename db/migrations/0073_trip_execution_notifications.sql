BEGIN;


-- =========================================================
-- 1. EXTEND ALLOWED NOTIFICATION TYPES
-- =========================================================

ALTER TABLE public.notifications
    DROP CONSTRAINT notifications_type_check;

ALTER TABLE public.notifications
    ADD CONSTRAINT notifications_type_check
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
            'trip_route_deviation_started',
            'trip_route_deviation_ended',
            'trip_stop_arrival',
            'trip_stop_departure',
            'trip_completed',
            'general'
        )
    );


-- =========================================================
-- 2. EXECUTION NOTIFICATION EVENT HISTORY
-- =========================================================

CREATE TABLE public.trip_execution_notification_events (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    trip_id UUID NOT NULL
        REFERENCES public.trips(id) ON DELETE RESTRICT,

    event_type TEXT NOT NULL
        CHECK (
            event_type IN (
                'stop_arrival',
                'stop_departure',
                'trip_completed'
            )
        ),

    execution_event_id UUID,

    completion_confirmation_id UUID,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_execution_notification_stop_event
        FOREIGN KEY (execution_event_id, trip_id)
        REFERENCES public.trip_stop_execution_events(id, trip_id)
        ON DELETE RESTRICT,

    CONSTRAINT fk_execution_notification_completion
        FOREIGN KEY (completion_confirmation_id)
        REFERENCES public.trip_completion_confirmations(id)
        ON DELETE RESTRICT,

    CONSTRAINT chk_execution_notification_source
        CHECK (
            (
                event_type IN ('stop_arrival', 'stop_departure')
                AND execution_event_id IS NOT NULL
                AND completion_confirmation_id IS NULL
            )
            OR
            (
                event_type = 'trip_completed'
                AND execution_event_id IS NULL
                AND completion_confirmation_id IS NOT NULL
            )
        ),

    CONSTRAINT uq_execution_notification_stop_event
        UNIQUE (execution_event_id),

    CONSTRAINT uq_execution_notification_completion
        UNIQUE (completion_confirmation_id)
);


CREATE INDEX idx_trip_execution_notification_events_trip
    ON public.trip_execution_notification_events (
        trip_id,
        created_at DESC
    );


-- =========================================================
-- 3. PREVENT EVENT MUTATION
-- =========================================================

CREATE OR REPLACE FUNCTION
public.prevent_trip_execution_notification_event_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION
        'TRIP_EXECUTION_NOTIFICATION_EVENTS_ARE_IMMUTABLE';
END;
$$;


CREATE TRIGGER trg_trip_execution_notification_events_immutable
BEFORE UPDATE OR DELETE
ON public.trip_execution_notification_events
FOR EACH ROW
EXECUTE FUNCTION
    public.prevent_trip_execution_notification_event_mutation();


-- =========================================================
-- 4. RESOLVE NOTIFICATION RECIPIENTS
--
-- Recipients:
-- - assigned active driver;
-- - active users with trip stop execution permission;
-- - active users with trip completion permission.
--
-- DISTINCT prevents duplicate notifications when a user
-- has multiple qualifying roles.
-- =========================================================

CREATE OR REPLACE FUNCTION
public.get_trip_execution_notification_recipients(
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
        SELECT employee.user_id
        FROM public.trips trip
        JOIN public.employees employee
            ON employee.id = trip.driver_id
        JOIN public.users app_user
            ON app_user.id = employee.user_id
        WHERE trip.id = p_trip_id
          AND employee.is_active = TRUE
          AND app_user.is_active = TRUE
          AND app_user.deleted_at IS NULL

        UNION

        SELECT app_user.id
        FROM public.users app_user
        JOIN public.user_roles user_role
            ON user_role.user_id = app_user.id
        JOIN public.role_permissions role_permission
            ON role_permission.role_id = user_role.role_id
        JOIN public.permissions permission
            ON permission.id = role_permission.permission_id
        WHERE app_user.is_active = TRUE
          AND app_user.deleted_at IS NULL
          AND permission.code IN (
              'trip_stop_execute',
              'trip_complete'
          )
    ) recipient
    WHERE recipient.user_id IS NOT NULL;
$$;


-- =========================================================
-- 5. CREATE NOTIFICATIONS FOR EXECUTION EVENTS
-- =========================================================

CREATE OR REPLACE FUNCTION
public.notify_trip_execution_event()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_notification_type TEXT;
    v_title TEXT;
    v_message TEXT;
    v_reference_type TEXT;
    v_reference_id UUID;
    v_deduplication_key TEXT;
    v_recipient RECORD;
BEGIN
    CASE NEW.event_type

        WHEN 'stop_arrival' THEN
            v_notification_type := 'trip_stop_arrival';
            v_title := 'Trip stop arrival confirmed';
            v_message :=
                'Arrival at a trip stop has been confirmed for trip '
                || NEW.trip_id::TEXT || '.';
            v_reference_type := 'trip_stop';
            v_reference_id := (
                SELECT tse.trip_stop_id
                FROM public.trip_stop_execution_events tse
                WHERE tse.id = NEW.execution_event_id
            );
            v_deduplication_key :=
                'trip-stop-arrival:' || NEW.execution_event_id::TEXT;

        WHEN 'stop_departure' THEN
            v_notification_type := 'trip_stop_departure';
            v_title := 'Trip stop departure confirmed';
            v_message :=
                'Departure from a trip stop has been confirmed for trip '
                || NEW.trip_id::TEXT || '.';
            v_reference_type := 'trip_stop';
            v_reference_id := (
                SELECT tse.trip_stop_id
                FROM public.trip_stop_execution_events tse
                WHERE tse.id = NEW.execution_event_id
            );
            v_deduplication_key :=
                'trip-stop-departure:' || NEW.execution_event_id::TEXT;

        WHEN 'trip_completed' THEN
            v_notification_type := 'trip_completed';
            v_title := 'Trip completed';
            v_message :=
                'Trip execution and cargo reconciliation have been completed for trip '
                || NEW.trip_id::TEXT || '.';
            v_reference_type := 'trip';
            v_reference_id := NEW.trip_id;
            v_deduplication_key :=
                'trip-completed:' || NEW.completion_confirmation_id::TEXT;

        ELSE
            RAISE EXCEPTION 'INVALID_TRIP_EXECUTION_NOTIFICATION_EVENT';

    END CASE;


    FOR v_recipient IN
        SELECT recipient.user_id
        FROM public.get_trip_execution_notification_recipients(
            NEW.trip_id
        ) recipient
    LOOP

        INSERT INTO public.notifications (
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
            v_recipient.user_id,
            v_notification_type,
            v_title,
            v_message,
            'normal',
            v_reference_type,
            v_reference_id,
            v_deduplication_key
        )
        ON CONFLICT (user_id, deduplication_key)
            WHERE deduplication_key IS NOT NULL
        DO NOTHING;

    END LOOP;

    RETURN NEW;
END;
$$;


CREATE TRIGGER trg_notify_trip_execution_event
AFTER INSERT
ON public.trip_execution_notification_events
FOR EACH ROW
EXECUTE FUNCTION public.notify_trip_execution_event();


-- =========================================================
-- 6. REGISTER STOP EXECUTION EVENTS
-- =========================================================

CREATE OR REPLACE FUNCTION
public.register_trip_stop_notification_event()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_event_type TEXT;
BEGIN
    CASE NEW.action
        WHEN 'arrival' THEN
            v_event_type := 'stop_arrival';

        WHEN 'departure' THEN
            v_event_type := 'stop_departure';

        ELSE
            RETURN NEW;
    END CASE;


    INSERT INTO public.trip_execution_notification_events (
        trip_id,
        event_type,
        execution_event_id
    )
    VALUES (
        NEW.trip_id,
        v_event_type,
        NEW.id
    )
    ON CONFLICT (execution_event_id)
    DO NOTHING;

    RETURN NEW;
END;
$$;


CREATE TRIGGER trg_register_trip_stop_notification_event
AFTER INSERT
ON public.trip_stop_execution_events
FOR EACH ROW
EXECUTE FUNCTION
    public.register_trip_stop_notification_event();


-- =========================================================
-- 7. REGISTER TRIP COMPLETION NOTIFICATION EVENT
-- =========================================================

CREATE OR REPLACE FUNCTION
public.register_trip_completion_notification_event()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    INSERT INTO public.trip_execution_notification_events (
        trip_id,
        event_type,
        completion_confirmation_id
    )
    VALUES (
        NEW.trip_id,
        'trip_completed',
        NEW.id
    )
    ON CONFLICT (completion_confirmation_id)
    DO NOTHING;

    RETURN NEW;
END;
$$;


CREATE TRIGGER trg_register_trip_completion_notification_event
AFTER INSERT
ON public.trip_completion_confirmations
FOR EACH ROW
EXECUTE FUNCTION
    public.register_trip_completion_notification_event();


-- =========================================================
-- 8. NOTIFICATION EVENT SUMMARY
-- =========================================================

CREATE OR REPLACE VIEW
public.v_trip_execution_notification_events AS
SELECT
    event.id AS event_id,
    event.trip_id,
    event.event_type,
    event.execution_event_id,
    event.completion_confirmation_id,
    event.created_at,

    CASE
        WHEN event.event_type IN ('stop_arrival', 'stop_departure')
            THEN stop_event.trip_stop_id
        ELSE NULL
    END AS trip_stop_id,

    COUNT(notification.id)::BIGINT
        AS notifications_created

FROM public.trip_execution_notification_events event

LEFT JOIN public.trip_stop_execution_events stop_event
    ON stop_event.id = event.execution_event_id

LEFT JOIN public.notifications notification
    ON notification.reference_id = CASE
        WHEN event.event_type = 'trip_completed'
            THEN event.trip_id
        ELSE stop_event.trip_stop_id
    END
   AND notification.reference_type = CASE
        WHEN event.event_type = 'trip_completed'
            THEN 'trip'
        ELSE 'trip_stop'
    END
   AND notification.notification_type = CASE
        WHEN event.event_type = 'stop_arrival'
            THEN 'trip_stop_arrival'
        WHEN event.event_type = 'stop_departure'
            THEN 'trip_stop_departure'
        ELSE 'trip_completed'
    END
   AND notification.deduplication_key = CASE
        WHEN event.event_type = 'stop_arrival'
            THEN 'trip-stop-arrival:' || event.execution_event_id::TEXT
        WHEN event.event_type = 'stop_departure'
            THEN 'trip-stop-departure:' || event.execution_event_id::TEXT
        ELSE
            'trip-completed:' || event.completion_confirmation_id::TEXT
    END

GROUP BY
    event.id,
    event.trip_id,
    event.event_type,
    event.execution_event_id,
    event.completion_confirmation_id,
    event.created_at,
    stop_event.trip_stop_id;


-- =========================================================
-- 9. FUNCTION PRIVILEGES
-- =========================================================

REVOKE ALL ON FUNCTION
    public.get_trip_execution_notification_recipients(UUID)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.notify_trip_execution_event()
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.register_trip_stop_notification_event()
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.register_trip_completion_notification_event()
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.prevent_trip_execution_notification_event_mutation()
FROM PUBLIC;


-- =========================================================
-- 10. DEPENDENCY VERIFICATION
-- =========================================================

DO $$
BEGIN
    IF to_regclass('public.notifications') IS NULL
       OR to_regclass('public.trips') IS NULL
       OR to_regclass('public.employees') IS NULL
       OR to_regclass('public.trip_stop_execution_events') IS NULL
       OR to_regclass('public.trip_completion_confirmations') IS NULL
       OR to_regclass('public.trip_execution_notification_events') IS NULL THEN
        RAISE EXCEPTION
            'TRIP_EXECUTION_NOTIFICATION_DEPENDENCY_TABLE_MISSING';
    END IF;

    IF to_regprocedure(
        'public.get_trip_execution_notification_recipients(uuid)'
    ) IS NULL
       OR to_regprocedure(
        'public.notify_trip_execution_event()'
    ) IS NULL THEN
        RAISE EXCEPTION
            'TRIP_EXECUTION_NOTIFICATION_DEPENDENCY_FUNCTION_MISSING';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint
        WHERE conrelid = 'public.notifications'::REGCLASS
          AND conname = 'notifications_type_check'
    ) THEN
        RAISE EXCEPTION
            'NOTIFICATION_TYPE_CONSTRAINT_MISSING';
    END IF;
END;
$$;


COMMIT;
