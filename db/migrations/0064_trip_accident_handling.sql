
BEGIN;

-- =========================================================
-- 1. ACCIDENT CASES
-- =========================================================

CREATE TABLE public.trip_accident_cases (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    trip_id UUID NOT NULL
        REFERENCES public.trips(id) ON DELETE RESTRICT,

    incident_id UUID NOT NULL UNIQUE
        REFERENCES public.trip_incidents(id) ON DELETE RESTRICT,

    reported_by UUID NOT NULL
        REFERENCES public.users(id) ON DELETE RESTRICT,

    occurred_at TIMESTAMPTZ NOT NULL,

    reported_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    description TEXT NOT NULL
        CHECK (
            LENGTH(BTRIM(description)) BETWEEN 1 AND 2000
        ),

    comment TEXT
        CHECK (
            comment IS NULL
            OR LENGTH(comment) <= 2000
        ),

    cargo_assessment TEXT NOT NULL DEFAULT 'presumed_destroyed'
        CHECK (
            cargo_assessment = 'presumed_destroyed'
        ),

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_trip_accident_cases_trip
    ON public.trip_accident_cases (
        trip_id,
        occurred_at DESC
    );

CREATE INDEX idx_trip_accident_cases_reporter
    ON public.trip_accident_cases (
        reported_by,
        reported_at DESC
    );


-- =========================================================
-- 2. ACCIDENT CARGO SNAPSHOT
-- =========================================================

CREATE TABLE public.trip_accident_cargo_items (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    accident_case_id UUID NOT NULL
        REFERENCES public.trip_accident_cases(id)
        ON DELETE RESTRICT,

    trip_id UUID NOT NULL
        REFERENCES public.trips(id)
        ON DELETE RESTRICT,

    shipment_id UUID NOT NULL
        REFERENCES public.shipments(id)
        ON DELETE RESTRICT,

    shipment_item_id UUID NOT NULL
        REFERENCES public.shipment_items(id)
        ON DELETE RESTRICT,

    product_id UUID NOT NULL
        REFERENCES public.products(id)
        ON DELETE RESTRICT,

    loaded_quantity BIGINT NOT NULL
        CHECK (loaded_quantity > 0),

    previously_received_quantity BIGINT NOT NULL DEFAULT 0
        CHECK (previously_received_quantity >= 0),

    previously_returned_quantity BIGINT NOT NULL DEFAULT 0
        CHECK (previously_returned_quantity >= 0),

    previously_lost_quantity BIGINT NOT NULL DEFAULT 0
        CHECK (previously_lost_quantity >= 0),

    previously_written_off_quantity BIGINT NOT NULL DEFAULT 0
        CHECK (previously_written_off_quantity >= 0),

    presumed_destroyed_quantity BIGINT NOT NULL
        CHECK (presumed_destroyed_quantity > 0),

    captured_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT uq_trip_accident_cargo_item
        UNIQUE (accident_case_id, shipment_item_id),

    CONSTRAINT chk_trip_accident_cargo_balance
        CHECK (
            presumed_destroyed_quantity =
                loaded_quantity
                - previously_received_quantity
                - previously_returned_quantity
                - previously_lost_quantity
                - previously_written_off_quantity
        )
);

CREATE INDEX idx_trip_accident_cargo_trip
    ON public.trip_accident_cargo_items (
        trip_id,
        shipment_id,
        shipment_item_id
    );

CREATE INDEX idx_trip_accident_cargo_case
    ON public.trip_accident_cargo_items (
        accident_case_id,
        shipment_item_id
    );


-- =========================================================
-- 3. IMMUTABLE ACCIDENT HISTORY
-- =========================================================

CREATE OR REPLACE FUNCTION
    public.prevent_trip_accident_history_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION
        'TRIP_ACCIDENT_HISTORY_IS_IMMUTABLE';
END;
$$;


CREATE TRIGGER trg_trip_accident_cases_immutable
BEFORE UPDATE OR DELETE
ON public.trip_accident_cases
FOR EACH ROW
EXECUTE FUNCTION
    public.prevent_trip_accident_history_mutation();


CREATE TRIGGER trg_trip_accident_cargo_items_immutable
BEFORE UPDATE OR DELETE
ON public.trip_accident_cargo_items
FOR EACH ROW
EXECUTE FUNCTION
    public.prevent_trip_accident_history_mutation();


-- =========================================================
-- 4. REGISTER ACCIDENT AND CAPTURE CARGO
--
-- This function is called by the incident trigger.
-- The existing report_trip_incident() function locks the
-- trip before inserting the incident.
-- =========================================================

CREATE OR REPLACE FUNCTION
    public.register_trip_accident_case()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_trip RECORD;
    v_case_id UUID;
    v_item RECORD;
    v_balance RECORD;
BEGIN
    IF NEW.incident_type <> 'accident' THEN
        RETURN NEW;
    END IF;

    -- The incident workflow must have locked the trip.
    SELECT
        t.id,
        t.status,
        t.actual_departure_at
    INTO v_trip
    FROM public.trips t
    WHERE t.id = NEW.trip_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRIP_NOT_FOUND';
    END IF;

    IF v_trip.status <> 'in_transit'
       OR v_trip.actual_departure_at IS NULL THEN
        RAISE EXCEPTION
            'ACCIDENT_REQUIRES_DEPARTED_TRIP';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.trip_accident_cases tac
        WHERE tac.trip_id = NEW.trip_id
    ) THEN
        RAISE EXCEPTION
            'TRIP_ACCIDENT_ALREADY_REGISTERED';
    END IF;

    INSERT INTO public.trip_accident_cases (
        trip_id,
        incident_id,
        reported_by,
        occurred_at,
        description,
        comment
    )
    VALUES (
        NEW.trip_id,
        NEW.id,
        NEW.reported_by,
        NEW.occurred_at,
        NEW.description,
        NEW.comment
    )
    RETURNING id
    INTO v_case_id;

    -- Capture the physical cargo balance at the time
    -- the accident is registered.
    FOR v_item IN
        SELECT
            s.id AS shipment_id,
            si.id AS shipment_item_id,
            si.product_id
        FROM public.shipments s
        JOIN public.shipment_items si
            ON si.shipment_id = s.id
        WHERE s.trip_id = NEW.trip_id
        ORDER BY s.id, si.id
    LOOP
        SELECT *
        INTO v_balance
        FROM public.get_shipment_item_physical_cargo_balance(
            v_item.shipment_item_id
        );

        IF NOT FOUND THEN
            RAISE EXCEPTION
                'ACCIDENT_CARGO_BALANCE_NOT_FOUND';
        END IF;

        -- Reject an inconsistent balance rather than
        -- recording an unreliable accident snapshot.
        PERFORM public.assert_shipment_item_cargo_balance(
            v_item.shipment_item_id
        );

        IF v_balance.unresolved_quantity > 0 THEN
            INSERT INTO public.trip_accident_cargo_items (
                accident_case_id,
                trip_id,
                shipment_id,
                shipment_item_id,
                product_id,
                loaded_quantity,
                previously_received_quantity,
                previously_returned_quantity,
                previously_lost_quantity,
                previously_written_off_quantity,
                presumed_destroyed_quantity,
                captured_at
            )
            VALUES (
                v_case_id,
                NEW.trip_id,
                v_item.shipment_id,
                v_item.shipment_item_id,
                v_item.product_id,
                v_balance.loaded_quantity,
                v_balance.received_quantity,
                v_balance.returned_quantity,
                v_balance.lost_quantity,
                v_balance.written_off_quantity,
                v_balance.unresolved_quantity,
                clock_timestamp()
            );
        END IF;
    END LOOP;

    RETURN NEW;
END;
$$;


CREATE TRIGGER trg_register_trip_accident_case
AFTER INSERT
ON public.trip_incidents
FOR EACH ROW
WHEN (NEW.incident_type = 'accident')
EXECUTE FUNCTION public.register_trip_accident_case();


-- =========================================================
-- 5. FREEZE CARGO OPERATIONS AFTER AN ACCIDENT
--
-- Once an accident is registered, normal physical cargo
-- operations for that trip are prohibited.
--
-- Accounting resolution is deliberately not performed here.
-- =========================================================

CREATE OR REPLACE FUNCTION
    public.prevent_cargo_operations_after_trip_accident()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_trip_id UUID;
BEGIN
    SELECT s.trip_id
    INTO v_trip_id
    FROM public.shipment_items si
    JOIN public.shipments s
        ON s.id = si.shipment_id
    WHERE si.id = NEW.shipment_item_id;

    IF NOT FOUND OR v_trip_id IS NULL THEN
        RAISE EXCEPTION
            'SHIPMENT_TRIP_NOT_FOUND';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.trip_accident_cases tac
        WHERE tac.trip_id = v_trip_id
    ) THEN
        RAISE EXCEPTION
            'CARGO_OPERATIONS_BLOCKED_BY_TRIP_ACCIDENT';
    END IF;

    RETURN NEW;
END;
$$;


CREATE TRIGGER trg_prevent_cargo_operations_after_accident
BEFORE INSERT
ON public.shipment_cargo_operations
FOR EACH ROW
EXECUTE FUNCTION
    public.prevent_cargo_operations_after_trip_accident();


-- =========================================================
-- 6. ACCIDENT CARGO SUMMARY VIEW
-- =========================================================

CREATE OR REPLACE VIEW public.v_trip_accident_cargo_summary
AS
SELECT
    tac.id AS accident_case_id,
    tac.trip_id,
    tac.incident_id,
    tac.reported_by,
    tac.occurred_at,
    tac.reported_at,
    tac.cargo_assessment,

    COUNT(taci.id)::BIGINT AS affected_item_count,

    COUNT(DISTINCT taci.shipment_id)::BIGINT
        AS affected_shipment_count,

    COALESCE(
        SUM(taci.loaded_quantity),
        0
    )::BIGINT AS loaded_quantity,

    COALESCE(
        SUM(taci.previously_received_quantity),
        0
    )::BIGINT AS previously_received_quantity,

    COALESCE(
        SUM(taci.previously_returned_quantity),
        0
    )::BIGINT AS previously_returned_quantity,

    COALESCE(
        SUM(taci.previously_lost_quantity),
        0
    )::BIGINT AS previously_lost_quantity,

    COALESCE(
        SUM(taci.previously_written_off_quantity),
        0
    )::BIGINT AS previously_written_off_quantity,

    COALESCE(
        SUM(taci.presumed_destroyed_quantity),
        0
    )::BIGINT AS presumed_destroyed_quantity

FROM public.trip_accident_cases tac

LEFT JOIN public.trip_accident_cargo_items taci
    ON taci.accident_case_id = tac.id

GROUP BY
    tac.id,
    tac.trip_id,
    tac.incident_id,
    tac.reported_by,
    tac.occurred_at,
    tac.reported_at,
    tac.cargo_assessment;


-- =========================================================
-- 7. ACCIDENT CARGO DETAILS VIEW
-- =========================================================

CREATE OR REPLACE VIEW public.v_trip_accident_cargo_details
AS
SELECT
    tac.id AS accident_case_id,
    tac.trip_id,
    tac.incident_id,
    tac.occurred_at AS accident_occurred_at,

    taci.shipment_id,
    taci.shipment_item_id,
    taci.product_id,

    taci.loaded_quantity,
    taci.previously_received_quantity,
    taci.previously_returned_quantity,
    taci.previously_lost_quantity,
    taci.previously_written_off_quantity,

    taci.presumed_destroyed_quantity,
    taci.captured_at

FROM public.trip_accident_cases tac

JOIN public.trip_accident_cargo_items taci
    ON taci.accident_case_id = tac.id;


-- =========================================================
-- 8. FUNCTION PRIVILEGES
-- =========================================================

REVOKE ALL ON FUNCTION
    public.register_trip_accident_case()
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.prevent_cargo_operations_after_trip_accident()
FROM PUBLIC;

REVOKE ALL ON FUNCTION
    public.prevent_trip_accident_history_mutation()
FROM PUBLIC;


-- =========================================================
-- 9. DEPENDENCY VERIFICATION
-- =========================================================

DO $$
BEGIN
    IF to_regclass('public.trip_incidents') IS NULL
       OR to_regclass('public.trips') IS NULL
       OR to_regclass('public.shipments') IS NULL
       OR to_regclass('public.shipment_items') IS NULL
       OR to_regclass('public.shipment_cargo_operations') IS NULL
       OR to_regclass('public.trip_accident_cases') IS NULL
       OR to_regclass('public.trip_accident_cargo_items') IS NULL THEN
        RAISE EXCEPTION
            'TRIP_ACCIDENT_DEPENDENCY_TABLE_MISSING';
    END IF;

    IF to_regprocedure(
        'public.get_shipment_item_physical_cargo_balance(uuid)'
    ) IS NULL
       OR to_regprocedure(
        'public.assert_shipment_item_cargo_balance(uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'TRIP_ACCIDENT_CARGO_BALANCE_FUNCTION_MISSING';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_trigger
        WHERE tgname = 'trg_register_trip_accident_case'
          AND tgrelid = 'public.trip_incidents'::REGCLASS
          AND NOT tgisinternal
    ) THEN
        RAISE EXCEPTION
            'TRIP_ACCIDENT_REGISTRATION_TRIGGER_MISSING';
    END IF;
END;
$$;

COMMIT;
