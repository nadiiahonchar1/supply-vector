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
            'trip_expense_registered',
            'general'
        )
    );


-- =========================================================
-- 2. EXPENSE NOTIFICATION EVENT HISTORY
-- =========================================================

CREATE TABLE public.trip_expense_notification_events (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    expense_id UUID NOT NULL UNIQUE
        REFERENCES public.trip_expenses(id) ON DELETE RESTRICT,

    trip_id UUID NOT NULL
        REFERENCES public.trips(id) ON DELETE RESTRICT,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);


CREATE INDEX idx_trip_expense_notification_events_trip
    ON public.trip_expense_notification_events (
        trip_id,
        created_at DESC
    );


-- =========================================================
-- 3. IMMUTABLE EVENT HISTORY
-- =========================================================

CREATE OR REPLACE FUNCTION
public.prevent_trip_expense_notification_event_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION
        'TRIP_EXPENSE_NOTIFICATION_EVENTS_ARE_IMMUTABLE';
END;
$$;


CREATE TRIGGER trg_trip_expense_notification_events_immutable
BEFORE UPDATE OR DELETE
ON public.trip_expense_notification_events
FOR EACH ROW
EXECUTE FUNCTION
    public.prevent_trip_expense_notification_event_mutation();


-- =========================================================
-- 4. REGISTER EVENT AFTER EXPENSE CREATION
-- =========================================================

CREATE OR REPLACE FUNCTION
public.register_trip_expense_notification_event()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    INSERT INTO public.trip_expense_notification_events (
        expense_id,
        trip_id
    )
    VALUES (
        NEW.id,
        NEW.trip_id
    )
    ON CONFLICT (expense_id) DO NOTHING;

    RETURN NEW;
END;
$$;


CREATE TRIGGER trg_register_trip_expense_notification_event
AFTER INSERT
ON public.trip_expenses
FOR EACH ROW
EXECUTE FUNCTION
    public.register_trip_expense_notification_event();


-- =========================================================
-- 5. SEND EXPENSE NOTIFICATIONS
--
-- Recipients are active users who have the existing
-- trip_expense_view permission.
--
-- The notification is inserted in the same transaction
-- as the expense and its event record.
-- =========================================================

CREATE OR REPLACE FUNCTION
public.notify_trip_expense_registered()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_expense RECORD;
    v_trip_number TEXT;
    v_title TEXT;
    v_message TEXT;
    v_recipient RECORD;
    v_deduplication_key TEXT;
BEGIN
    SELECT
        expense.id,
        expense.trip_id,
        expense.category,
        expense.amount,
        expense.currency,
        expense.registered_by,
        trip.trip_number
    INTO v_expense
    FROM public.trip_expenses expense
    JOIN public.trips trip
        ON trip.id = expense.trip_id
    WHERE expense.id = NEW.expense_id
      AND expense.trip_id = NEW.trip_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_EXPENSE_NOTIFICATION_SOURCE_NOT_FOUND';
    END IF;


    v_trip_number := COALESCE(
        v_expense.trip_number,
        v_expense.trip_id::TEXT
    );

    v_title := 'New trip expense registered';

    v_message :=
        'A new '
        || v_expense.category
        || ' expense was registered for trip '
        || v_trip_number
        || ': '
        || TO_CHAR(v_expense.amount, 'FM999999999999990.00')
        || ' '
        || BTRIM(v_expense.currency)
        || '.';

    v_deduplication_key :=
        'trip-expense-registered:' || v_expense.id::TEXT;


    FOR v_recipient IN
        SELECT DISTINCT app_user.id AS user_id
        FROM public.users app_user
        JOIN public.user_roles user_role
            ON user_role.user_id = app_user.id
        JOIN public.role_permissions role_permission
            ON role_permission.role_id = user_role.role_id
        JOIN public.permissions permission
            ON permission.id = role_permission.permission_id
        WHERE app_user.is_active = TRUE
          AND app_user.deleted_at IS NULL
          AND permission.code = 'trip_expense_view'
          AND app_user.id <> v_expense.registered_by
        ORDER BY app_user.id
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
            'trip_expense_registered',
            v_title,
            v_message,
            'normal',
            'trip_expense',
            v_expense.id,
            v_deduplication_key
        )
        ON CONFLICT (user_id, deduplication_key)
            WHERE deduplication_key IS NOT NULL
        DO NOTHING;

    END LOOP;

    RETURN NEW;
END;
$$;


CREATE TRIGGER trg_notify_trip_expense_registered
AFTER INSERT
ON public.trip_expense_notification_events
FOR EACH ROW
EXECUTE FUNCTION
    public.notify_trip_expense_registered();


-- =========================================================
-- 6. EXPENSE NOTIFICATION SUMMARY
-- =========================================================

CREATE OR REPLACE VIEW
public.v_trip_expense_notification_events AS
SELECT
    event.id AS event_id,
    event.expense_id,
    event.trip_id,
    event.created_at,

    COUNT(notification.id)::BIGINT
        AS notifications_created

FROM public.trip_expense_notification_events event

LEFT JOIN public.notifications notification
    ON notification.reference_type = 'trip_expense'
   AND notification.reference_id = event.expense_id
   AND notification.notification_type = 'trip_expense_registered'
   AND notification.deduplication_key =
       'trip-expense-registered:' || event.expense_id::TEXT

GROUP BY
    event.id,
    event.expense_id,
    event.trip_id,
    event.created_at;


-- =========================================================
-- 7. FUNCTION PRIVILEGES
-- =========================================================

REVOKE ALL ON FUNCTION
    public.prevent_trip_expense_notification_event_mutation()
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.register_trip_expense_notification_event()
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.notify_trip_expense_registered()
FROM PUBLIC;


-- =========================================================
-- 8. DEPENDENCY VERIFICATION
-- =========================================================

DO $$
BEGIN
    IF to_regclass('public.notifications') IS NULL
       OR to_regclass('public.trip_expenses') IS NULL
       OR to_regclass('public.trips') IS NULL
       OR to_regclass('public.trip_expense_notification_events') IS NULL THEN
        RAISE EXCEPTION
            'TRIP_EXPENSE_NOTIFICATION_DEPENDENCY_TABLE_MISSING';
    END IF;

    IF to_regclass('public.v_trip_expense_notification_events') IS NULL THEN
        RAISE EXCEPTION
            'TRIP_EXPENSE_NOTIFICATION_VIEW_MISSING';
    END IF;

    IF to_regprocedure(
        'public.notify_trip_expense_registered()'
    ) IS NULL THEN
        RAISE EXCEPTION
            'TRIP_EXPENSE_NOTIFICATION_FUNCTION_MISSING';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.permissions
        WHERE code = 'trip_expense_view'
    ) THEN
        RAISE EXCEPTION
            'TRIP_EXPENSE_VIEW_PERMISSION_MISSING';
    END IF;
END;
$$;


COMMIT;
