-- =========================================================
-- 1. PARTIAL CANCELLATION HISTORY
-- =========================================================

CREATE TABLE transfer_request_item_cancellations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    transfer_request_item_id UUID NOT NULL
        REFERENCES transfer_request_items(id) ON DELETE RESTRICT,

    quantity INTEGER NOT NULL
        CHECK (quantity > 0),

    reason TEXT NOT NULL
        CHECK (BTRIM(reason) <> ''),

    operation_key UUID NOT NULL UNIQUE,

    created_by UUID NOT NULL
        REFERENCES users(id) ON DELETE RESTRICT,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);


-- =========================================================
-- 2. CANCELLATION SOURCE ALLOCATION
-- =========================================================

CREATE TABLE transfer_request_item_cancellation_sources (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    cancellation_id UUID NOT NULL
        REFERENCES transfer_request_item_cancellations(id)
        ON DELETE RESTRICT,

    transfer_request_source_id UUID NOT NULL
        REFERENCES transfer_request_sources(id)
        ON DELETE RESTRICT,

    quantity INTEGER NOT NULL
        CHECK (quantity > 0),

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT uq_cancellation_source
        UNIQUE (cancellation_id, transfer_request_source_id)
);


-- =========================================================
-- 3. CANCELLATION RESERVATION RELEASE HISTORY
-- =========================================================

CREATE TABLE transfer_request_item_cancellation_reservations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    cancellation_id UUID NOT NULL
        REFERENCES transfer_request_item_cancellations(id)
        ON DELETE RESTRICT,

    reservation_id UUID NOT NULL
        REFERENCES inventory_reservations(id)
        ON DELETE RESTRICT,

    quantity INTEGER NOT NULL
        CHECK (quantity > 0),

    reservation_movement_id UUID NOT NULL
        REFERENCES inventory_reservation_movements(id)
        ON DELETE RESTRICT,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT uq_cancellation_reservation
        UNIQUE (cancellation_id, reservation_id)
);


-- =========================================================
-- 4. IMMUTABLE CANCELLATION HISTORY
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_transfer_cancellation_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'TRANSFER_REQUEST_CANCELLATION_IMMUTABLE';
END;
$$;


CREATE TRIGGER trg_transfer_request_cancellations_immutable
BEFORE UPDATE OR DELETE
ON transfer_request_item_cancellations
FOR EACH ROW
EXECUTE FUNCTION prevent_transfer_cancellation_mutation();


CREATE TRIGGER trg_transfer_request_cancellation_sources_immutable
BEFORE UPDATE OR DELETE
ON transfer_request_item_cancellation_sources
FOR EACH ROW
EXECUTE FUNCTION prevent_transfer_cancellation_mutation();


CREATE TRIGGER trg_transfer_request_cancellation_reservations_immutable
BEFORE UPDATE OR DELETE
ON transfer_request_item_cancellation_reservations
FOR EACH ROW
EXECUTE FUNCTION prevent_transfer_cancellation_mutation();


-- =========================================================
-- 5. PARTIAL CANCELLATION
-- =========================================================

CREATE OR REPLACE FUNCTION cancel_transfer_request_quantity(
    p_transfer_request_item_id UUID,
    p_quantity INTEGER,
    p_reservation_releases JSONB,
    p_user_id UUID,
    p_operation_key UUID,
    p_reason TEXT
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_request_id UUID;
    v_request RECORD;
    v_item RECORD;
    v_existing RECORD;

    v_cancellation_id UUID;

    v_received BIGINT;
    v_loaded BIGINT;
    v_unloaded BIGINT;
    v_resolved BIGINT;
    v_unresolved BIGINT;

    v_active_reserved BIGINT;
    v_selected_release BIGINT;
    v_unreserved_cancel BIGINT;

    v_release RECORD;
    v_reservation RECORD;
    v_source RECORD;

    v_source_received BIGINT;
    v_source_loaded BIGINT;
    v_source_unloaded BIGINT;
    v_source_resolved BIGINT;
    v_source_unresolved BIGINT;
    v_source_reserved BIGINT;
    v_source_selected_release BIGINT;
    v_source_cancelled BIGINT;
    v_source_capacity BIGINT;
    v_source_cancel_quantity BIGINT;

    v_release_operation_key UUID;
    v_release_movement_id UUID;
    v_release_reason TEXT;

    v_remaining_cancel BIGINT;
    v_new_allocation BIGINT;
BEGIN
    -- -----------------------------------------------------
    -- 5.1. Basic validation
    -- -----------------------------------------------------

    IF p_transfer_request_item_id IS NULL
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'REQUIRED_ARGUMENT_MISSING';
    END IF;

    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;

    IF p_reservation_releases IS NULL
       OR jsonb_typeof(p_reservation_releases) <> 'array' THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_RELEASE_LIST';
    END IF;

    IF NULLIF(BTRIM(p_reason), '') IS NULL
       OR LENGTH(BTRIM(p_reason)) > 2000 THEN
        RAISE EXCEPTION 'CANCELLATION_REASON_REQUIRED';
    END IF;


    -- -----------------------------------------------------
    -- 5.2. Idempotency
    -- -----------------------------------------------------

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    SELECT *
    INTO v_existing
    FROM transfer_request_item_cancellations
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.transfer_request_item_id
                IS DISTINCT FROM p_transfer_request_item_id
           OR v_existing.quantity
                IS DISTINCT FROM p_quantity
           OR v_existing.reason
                IS DISTINCT FROM BTRIM(p_reason)
           OR v_existing.created_by
                IS DISTINCT FROM p_user_id THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.id;
    END IF;


    -- -----------------------------------------------------
    -- 5.3. Discover request without acquiring a row lock
    -- -----------------------------------------------------

    SELECT transfer_request_id
    INTO v_request_id
    FROM transfer_request_items
    WHERE id = p_transfer_request_item_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;


    -- -----------------------------------------------------
    -- 5.4. Canonical lock order:
    --      request -> item -> sources
    -- -----------------------------------------------------

    SELECT *
    INTO v_request
    FROM transfer_requests
    WHERE id = v_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    SELECT *
    INTO v_item
    FROM transfer_request_items
    WHERE id = p_transfer_request_item_id
      AND transfer_request_id = v_request.id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;

    IF v_request.status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_CANCELLABLE';
    END IF;

    -- Lock all source allocations in deterministic order
    -- before touching reservations or inventory.
    PERFORM trs.id
    FROM transfer_request_sources trs
    WHERE trs.transfer_request_item_id = v_item.id
    ORDER BY trs.id
    FOR UPDATE;


    -- -----------------------------------------------------
    -- 5.5. Validate reservation release payload
    -- -----------------------------------------------------

    IF EXISTS (
        SELECT 1
        FROM jsonb_to_recordset(p_reservation_releases)
            AS r(reservation_id UUID, quantity INTEGER)
        WHERE r.reservation_id IS NULL
           OR r.quantity IS NULL
           OR r.quantity <= 0
    ) THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_RELEASE_ENTRY';
    END IF;

    IF (
        SELECT COUNT(*)
        FROM jsonb_to_recordset(p_reservation_releases)
            AS r(reservation_id UUID, quantity INTEGER)
    ) <> (
        SELECT COUNT(DISTINCT r.reservation_id)
        FROM jsonb_to_recordset(p_reservation_releases)
            AS r(reservation_id UUID, quantity INTEGER)
    ) THEN
        RAISE EXCEPTION 'DUPLICATE_RESERVATION_RELEASE';
    END IF;

    SELECT COALESCE(SUM(r.quantity), 0)::BIGINT
    INTO v_selected_release
    FROM jsonb_to_recordset(p_reservation_releases)
        AS r(reservation_id UUID, quantity INTEGER);

    IF v_selected_release > p_quantity THEN
        RAISE EXCEPTION 'RESERVATION_RELEASE_EXCEEDS_CANCELLATION';
    END IF;

    v_unreserved_cancel := p_quantity - v_selected_release;


    -- -----------------------------------------------------
    -- 5.6. Validate selected reservations belong to item
    -- -----------------------------------------------------

    FOR v_release IN
        SELECT
            r.reservation_id,
            r.quantity
        FROM jsonb_to_recordset(p_reservation_releases)
            AS r(reservation_id UUID, quantity INTEGER)
        ORDER BY r.reservation_id
    LOOP
        SELECT *
        INTO v_reservation
        FROM inventory_reservations
        WHERE id = v_release.reservation_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'INVENTORY_RESERVATION_NOT_FOUND';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM transfer_request_sources trs
            WHERE trs.id = v_reservation.transfer_request_source_id
              AND trs.transfer_request_item_id = v_item.id
        ) THEN
            RAISE EXCEPTION 'RESERVATION_SOURCE_MISMATCH';
        END IF;

        IF v_reservation.reserved_quantity
           - v_reservation.consumed_quantity
           - v_reservation.released_quantity
           < v_release.quantity THEN
            RAISE EXCEPTION 'RESERVATION_RELEASE_EXCEEDS_REMAINING';
        END IF;
    END LOOP;


    -- -----------------------------------------------------
    -- 5.7. Calculate item cargo balance
    -- -----------------------------------------------------

    SELECT
        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'receive'
            ),
            0
        )::BIGINT,

        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'load'
            ),
            0
        )::BIGINT,

        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type = 'unload_before_departure'
            ),
            0
        )::BIGINT,

        COALESCE(
            SUM(sco.quantity) FILTER (
                WHERE sco.operation_type IN (
                    'receive',
                    'return',
                    'loss',
                    'writeoff'
                )
            ),
            0
        )::BIGINT
    INTO
        v_received,
        v_loaded,
        v_unloaded,
        v_resolved
    FROM transfer_request_sources trs
    JOIN shipment_items si
        ON si.transfer_request_source_id = trs.id
    JOIN shipment_cargo_operations sco
        ON sco.shipment_item_id = si.id
    WHERE trs.transfer_request_item_id = v_item.id;

    v_unresolved := v_loaded - v_unloaded - v_resolved;

    IF v_unresolved < 0 THEN
        RAISE EXCEPTION 'INVALID_CARGO_BALANCE';
    END IF;


    -- -----------------------------------------------------
    -- 5.8. Calculate active reservation balance
    -- -----------------------------------------------------

    SELECT COALESCE(
        SUM(
            ir.reserved_quantity::BIGINT
            - ir.consumed_quantity::BIGINT
            - ir.released_quantity::BIGINT
        ),
        0
    )
    INTO v_active_reserved
    FROM inventory_reservations ir
    JOIN transfer_request_sources trs
        ON trs.id = ir.transfer_request_source_id
    WHERE trs.transfer_request_item_id = v_item.id;

    IF v_active_reserved < 0 THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_BALANCE';
    END IF;

    IF v_item.cancelled_quantity::BIGINT
       + v_received
       + v_unresolved
       + v_active_reserved
       > v_item.requested_quantity THEN
        RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_BALANCE';
    END IF;

    IF p_quantity::BIGINT >
       v_item.requested_quantity::BIGINT
       - v_item.cancelled_quantity::BIGINT
       - v_received
       - v_unresolved THEN
        RAISE EXCEPTION 'CANCELLATION_EXCEEDS_REMAINING_NEED';
    END IF;

    IF p_quantity::BIGINT >
       v_item.requested_quantity::BIGINT
       - v_item.cancelled_quantity::BIGINT
       - v_received
       - v_unresolved
       - v_active_reserved
       + v_selected_release THEN
        RAISE EXCEPTION 'CANCELLATION_EXCEEDS_UNCOMMITTED_QUANTITY';
    END IF;


    -- -----------------------------------------------------
    -- 5.9. Create immutable cancellation record
    -- -----------------------------------------------------

    INSERT INTO transfer_request_item_cancellations (
        transfer_request_item_id,
        quantity,
        reason,
        operation_key,
        created_by
    )
    VALUES (
        v_item.id,
        p_quantity,
        BTRIM(p_reason),
        p_operation_key,
        p_user_id
    )
    RETURNING id
    INTO v_cancellation_id;


    -- -----------------------------------------------------
    -- 5.10. Release explicitly selected reservations
    -- -----------------------------------------------------

    FOR v_release IN
        SELECT
            r.reservation_id,
            r.quantity
        FROM jsonb_to_recordset(p_reservation_releases)
            AS r(reservation_id UUID, quantity INTEGER)
        ORDER BY r.reservation_id
    LOOP
        SELECT *
        INTO v_reservation
        FROM inventory_reservations
        WHERE id = v_release.reservation_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'INVENTORY_RESERVATION_NOT_FOUND';
        END IF;

        v_release_operation_key := gen_random_uuid();

        v_release_reason :=
            'Transfer request quantity cancellation: '
            || BTRIM(p_reason);

        PERFORM release_inventory_reservation(
            v_release.reservation_id,
            v_release.quantity,
            v_release_reason,
            'transfer_request_item_cancellation',
            v_cancellation_id,
            p_user_id,
            v_release_operation_key
        );

        SELECT id
        INTO v_release_movement_id
        FROM inventory_reservation_movements
        WHERE operation_key = v_release_operation_key;

        IF v_release_movement_id IS NULL THEN
            RAISE EXCEPTION 'RESERVATION_RELEASE_MOVEMENT_NOT_FOUND';
        END IF;

        INSERT INTO transfer_request_item_cancellation_reservations (
            cancellation_id,
            reservation_id,
            quantity,
            reservation_movement_id
        )
        VALUES (
            v_cancellation_id,
            v_release.reservation_id,
            v_release.quantity,
            v_release_movement_id
        );

        INSERT INTO transfer_request_item_cancellation_sources (
            cancellation_id,
            transfer_request_source_id,
            quantity
        )
        SELECT
            v_cancellation_id,
            ir.transfer_request_source_id,
            v_release.quantity
        FROM inventory_reservations ir
        WHERE ir.id = v_release.reservation_id
        ON CONFLICT (
            cancellation_id,
            transfer_request_source_id
        )
        DO UPDATE
        SET quantity =
            transfer_request_item_cancellation_sources.quantity
            + EXCLUDED.quantity;
    END LOOP;


    -- -----------------------------------------------------
    -- 5.11. Attribute unreserved cancellation to sources
    -- -----------------------------------------------------

    v_remaining_cancel := v_unreserved_cancel;

    FOR v_source IN
        SELECT
            trs.id,
            trs.allocated_quantity,
            trs.is_active
        FROM transfer_request_sources trs
        WHERE trs.transfer_request_item_id = v_item.id
          AND trs.is_active = TRUE
        ORDER BY trs.id
    LOOP
        EXIT WHEN v_remaining_cancel = 0;

        SELECT
            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'receive'
                ),
                0
            )::BIGINT,

            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'load'
                ),
                0
            )::BIGINT,

            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type = 'unload_before_departure'
                ),
                0
            )::BIGINT,

            COALESCE(
                SUM(sco.quantity) FILTER (
                    WHERE sco.operation_type IN (
                        'receive',
                        'return',
                        'loss',
                        'writeoff'
                    )
                ),
                0
            )::BIGINT
        INTO
            v_source_received,
            v_source_loaded,
            v_source_unloaded,
            v_source_resolved
        FROM shipment_items si
        JOIN shipment_cargo_operations sco
            ON sco.shipment_item_id = si.id
        WHERE si.transfer_request_source_id = v_source.id;

        v_source_unresolved :=
            v_source_loaded
            - v_source_unloaded
            - v_source_resolved;

        IF v_source_unresolved < 0 THEN
            RAISE EXCEPTION 'INVALID_SOURCE_CARGO_BALANCE';
        END IF;

        SELECT COALESCE(
            SUM(
                ir.reserved_quantity::BIGINT
                - ir.consumed_quantity::BIGINT
                - ir.released_quantity::BIGINT
            ),
            0
        )
        INTO v_source_reserved
        FROM inventory_reservations ir
        WHERE ir.transfer_request_source_id = v_source.id;

        SELECT COALESCE(SUM(r.quantity), 0)::BIGINT
        INTO v_source_selected_release
        FROM jsonb_to_recordset(p_reservation_releases)
            AS r(reservation_id UUID, quantity INTEGER)
        JOIN inventory_reservations ir
            ON ir.id = r.reservation_id
        WHERE ir.transfer_request_source_id = v_source.id;

        SELECT COALESCE(SUM(quantity), 0)::BIGINT
        INTO v_source_cancelled
        FROM transfer_request_item_cancellation_sources
        WHERE transfer_request_source_id = v_source.id;

        v_source_capacity :=
            v_source.allocated_quantity::BIGINT
            - v_source_received
            - v_source_unresolved
            - v_source_reserved
            + v_source_selected_release
            - v_source_cancelled;

        IF v_source_capacity < 0 THEN
            RAISE EXCEPTION 'INVALID_SOURCE_ALLOCATION_BALANCE';
        END IF;

        v_source_cancel_quantity := LEAST(
            v_remaining_cancel,
            v_source_capacity
        );

        IF v_source_cancel_quantity <= 0 THEN
            CONTINUE;
        END IF;

        INSERT INTO transfer_request_item_cancellation_sources (
            cancellation_id,
            transfer_request_source_id,
            quantity
        )
        VALUES (
            v_cancellation_id,
            v_source.id,
            v_source_cancel_quantity::INTEGER
        )
        ON CONFLICT (
            cancellation_id,
            transfer_request_source_id
        )
        DO UPDATE
        SET quantity =
            transfer_request_item_cancellation_sources.quantity
            + EXCLUDED.quantity;

        v_remaining_cancel :=
            v_remaining_cancel - v_source_cancel_quantity;
    END LOOP;

    IF v_remaining_cancel > 0 THEN
        RAISE EXCEPTION 'CANCELLATION_SOURCE_ALLOCATION_INSUFFICIENT';
    END IF;


    -- -----------------------------------------------------
    -- 5.12. Update item cancellation quantity
    -- -----------------------------------------------------

    UPDATE transfer_request_items
    SET
        cancelled_quantity = cancelled_quantity + p_quantity,
        updated_at = NOW()
    WHERE id = v_item.id;


    -- -----------------------------------------------------
    -- 5.13. Recalculate request status
    -- -----------------------------------------------------

    PERFORM recalculate_transfer_request_status(
        v_request.id
    );

    RETURN v_cancellation_id;
END;
$$;


-- =========================================================
-- 6. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.cancel_transfer_request_quantity(uuid,integer,jsonb,uuid,uuid,text)'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_QUANTITY_CANCELLATION_FUNCTION_MISSING';
    END IF;

    IF to_regprocedure(
        'public.release_inventory_reservation(uuid,integer,text,text,uuid,uuid,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION 'RELEASE_INVENTORY_RESERVATION_FUNCTION_MISSING';
    END IF;

    IF to_regclass(
        'public.transfer_request_item_cancellation_sources'
    ) IS NULL THEN
        RAISE EXCEPTION 'CANCELLATION_SOURCE_HISTORY_TABLE_MISSING';
    END IF;

    IF to_regclass(
        'public.transfer_request_item_cancellation_reservations'
    ) IS NULL THEN
        RAISE EXCEPTION 'CANCELLATION_RESERVATION_HISTORY_TABLE_MISSING';
    END IF;
END;
$$;
