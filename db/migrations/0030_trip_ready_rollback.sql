
BEGIN;

-- =========================================================
-- 1. PERMISSION TO RETURN A READY TRIP TO PLANNING
-- =========================================================

INSERT INTO permissions (code, name)
VALUES (
    'trip_return_to_planned',
    'Return trip to planning'
)
ON CONFLICT (code) DO NOTHING;


-- =========================================================
-- 2. TRIP PLANNING RETURN HISTORY
-- =========================================================

CREATE TABLE trip_planning_returns (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    trip_id UUID NOT NULL
        REFERENCES trips(id) ON DELETE RESTRICT,

    previous_route_version INTEGER NOT NULL
        CHECK (previous_route_version > 0),

    new_route_version INTEGER NOT NULL
        CHECK (new_route_version > previous_route_version),

    reason TEXT NOT NULL
        CHECK (LENGTH(BTRIM(reason)) BETWEEN 1 AND 2000),

    returned_by UUID NOT NULL
        REFERENCES users(id) ON DELETE RESTRICT,

    operation_key UUID NOT NULL UNIQUE,

    returned_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_trip_planning_return_previous_version
        FOREIGN KEY (trip_id, previous_route_version)
        REFERENCES trip_route_versions(trip_id, version_number)
        ON DELETE RESTRICT,

    CONSTRAINT fk_trip_planning_return_new_version
        FOREIGN KEY (trip_id, new_route_version)
        REFERENCES trip_route_versions(trip_id, version_number)
        ON DELETE RESTRICT
);

CREATE INDEX idx_trip_planning_returns_trip
    ON trip_planning_returns(trip_id, returned_at DESC);


-- =========================================================
-- 3. IMMUTABLE PLANNING RETURN HISTORY
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_trip_planning_return_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'TRIP_PLANNING_RETURN_HISTORY_IS_IMMUTABLE';
END;
$$;

CREATE TRIGGER trg_trip_planning_returns_immutable
BEFORE UPDATE OR DELETE
ON trip_planning_returns
FOR EACH ROW
EXECUTE FUNCTION prevent_trip_planning_return_mutation();


-- =========================================================
-- 4. PERMISSION CHECK
-- =========================================================

CREATE OR REPLACE FUNCTION user_can_return_trip_to_planned(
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
          AND p.code = 'trip_return_to_planned'
    );
$$;


-- =========================================================
-- 5. VALIDATE CARGO BEFORE RETURNING TRIP TO PLANNING
-- =========================================================

CREATE OR REPLACE FUNCTION assert_trip_cargo_unloaded_before_rollback(
    p_trip_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_shipment RECORD;
    v_item RECORD;
BEGIN
    FOR v_shipment IN
        SELECT s.id
        FROM shipments s
        WHERE s.trip_id = p_trip_id
        ORDER BY s.id
    LOOP
        FOR v_item IN
            SELECT
                si.id,
                balance.unresolved_quantity
            FROM shipment_items si
            CROSS JOIN LATERAL
                get_shipment_item_cargo_balance(si.id) balance
            WHERE si.shipment_id = v_shipment.id
            ORDER BY si.id
        LOOP
            IF v_item.unresolved_quantity <> 0 THEN
                RAISE EXCEPTION
                    'TRIP_HAS_UNRESOLVED_CARGO'
                    USING DETAIL = FORMAT(
                        'Shipment item %s has %s unresolved units',
                        v_item.id,
                        v_item.unresolved_quantity
                    );
            END IF;
        END LOOP;
    END LOOP;
END;
$$;


-- =========================================================
-- 6. RETURN A READY TRIP TO PLANNING
-- =========================================================

CREATE OR REPLACE FUNCTION return_trip_to_planned(
    p_trip_id UUID,
    p_user_id UUID,
    p_reason TEXT,
    p_operation_key UUID
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_trip RECORD;
    v_existing RECORD;

    v_return_id UUID;
    v_new_route_version INTEGER;
    v_new_route_snapshot JSONB;
BEGIN
    -- -----------------------------------------------------
    -- Basic validation
    -- -----------------------------------------------------

    IF p_trip_id IS NULL
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'REQUIRED_PARAMETER_IS_MISSING';
    END IF;

    IF NULLIF(BTRIM(p_reason), '') IS NULL
       OR LENGTH(BTRIM(p_reason)) > 2000 THEN
        RAISE EXCEPTION 'INVALID_TRIP_RETURN_REASON';
    END IF;

    IF NOT user_can_return_trip_to_planned(p_user_id) THEN
        RAISE EXCEPTION 'PERMISSION_DENIED';
    END IF;


    -- -----------------------------------------------------
    -- Lock trip first
    -- -----------------------------------------------------

    SELECT *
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
    FROM trip_planning_returns
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.trip_id IS DISTINCT FROM p_trip_id
           OR v_existing.returned_by IS DISTINCT FROM p_user_id
           OR v_existing.reason IS DISTINCT FROM BTRIM(p_reason) THEN
            RAISE EXCEPTION 'OPERATION_KEY_PAYLOAD_MISMATCH';
        END IF;

        RETURN v_existing.id;
    END IF;


    -- -----------------------------------------------------
    -- Validate current trip state
    -- -----------------------------------------------------

    IF v_trip.status <> 'ready' THEN
        RAISE EXCEPTION 'TRIP_MUST_BE_READY_TO_RETURN_TO_PLANNING';
    END IF;

    IF v_trip.actual_departure_at IS NOT NULL THEN
        RAISE EXCEPTION 'TRIP_HAS_ALREADY_DEPARTED';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM trip_stops
        WHERE trip_id = p_trip_id
          AND (
              actual_arrival_at IS NOT NULL
              OR actual_departure_at IS NOT NULL
          )
    ) THEN
        RAISE EXCEPTION 'TRIP_HAS_RECORDED_STOP_ACTIVITY';
    END IF;


    -- -----------------------------------------------------
    -- Validate current route version
    -- -----------------------------------------------------

    IF NOT EXISTS (
        SELECT 1
        FROM trip_route_versions
        WHERE trip_id = p_trip_id
          AND version_number = v_trip.route_version
    ) THEN
        RAISE EXCEPTION 'CURRENT_TRIP_ROUTE_VERSION_NOT_FOUND';
    END IF;


    -- -----------------------------------------------------
    -- Ensure no unresolved cargo remains on the trip
    -- -----------------------------------------------------

    PERFORM assert_trip_cargo_unloaded_before_rollback(
        p_trip_id
    );


    -- -----------------------------------------------------
    -- Validate and snapshot the current route
    -- -----------------------------------------------------

    PERFORM validate_trip_route_sequence(p_trip_id);

    v_new_route_snapshot :=
        get_trip_route_snapshot(p_trip_id);

    IF JSONB_ARRAY_LENGTH(v_new_route_snapshot) < 2 THEN
        RAISE EXCEPTION 'TRIP_ROUTE_REQUIRES_AT_LEAST_TWO_STOPS';
    END IF;


    -- -----------------------------------------------------
    -- Create a new route version
    -- -----------------------------------------------------

    SELECT COALESCE(MAX(version_number), 0) + 1
    INTO v_new_route_version
    FROM trip_route_versions
    WHERE trip_id = p_trip_id;

    INSERT INTO trip_route_versions (
        trip_id,
        version_number,
        reason,
        route_snapshot,
        created_by
    )
    VALUES (
        p_trip_id,
        v_new_route_version,
        BTRIM(p_reason),
        v_new_route_snapshot,
        p_user_id
    );


    -- -----------------------------------------------------
    -- Return trip to planning
    -- -----------------------------------------------------

    UPDATE trips
    SET
        status = 'planned',
        route_version = v_new_route_version,
        updated_by = p_user_id,
        updated_at = NOW()
    WHERE id = p_trip_id;


    -- -----------------------------------------------------
    -- Record immutable planning return history
    -- -----------------------------------------------------

    INSERT INTO trip_planning_returns (
        trip_id,
        previous_route_version,
        new_route_version,
        reason,
        returned_by,
        operation_key
    )
    VALUES (
        p_trip_id,
        v_trip.route_version,
        v_new_route_version,
        BTRIM(p_reason),
        p_user_id,
        p_operation_key
    )
    RETURNING id
    INTO v_return_id;

    RETURN v_return_id;
END;
$$;

COMMIT;
