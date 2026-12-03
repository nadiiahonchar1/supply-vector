-- =========================================================
-- 1. REPLACE RESERVATION RELEASE
-- =========================================================

CREATE OR REPLACE FUNCTION release_inventory_reservation(
    p_reservation_id UUID,
    p_quantity INTEGER,
    p_reason TEXT,
    p_reference_type TEXT,
    p_reference_id UUID,
    p_user_id UUID,
    p_operation_key UUID
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_reservation RECORD;
    v_inventory RECORD;
    v_existing RECORD;

    v_inventory_id UUID;
    v_storage_point_id UUID;
    v_remaining_reserved INTEGER;
BEGIN
    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;

    IF p_reason IS NULL OR BTRIM(p_reason) = '' THEN
        RAISE EXCEPTION 'RELEASE_REASON_REQUIRED';
    END IF;

    IF p_operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'ACTOR_REQUIRED';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    SELECT *
    INTO v_existing
    FROM inventory_reservation_movements
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.movement_type <> 'release'
           OR v_existing.quantity <> p_quantity
           OR v_existing.reference_type IS DISTINCT FROM p_reference_type
           OR v_existing.reference_id IS DISTINCT FROM p_reference_id
           OR v_existing.reservation_id <> p_reservation_id
           OR v_existing.reason <> p_reason
           OR v_existing.created_by <> p_user_id THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.reservation_id;
    END IF;

    SELECT ir.inventory_id
    INTO v_inventory_id
    FROM inventory_reservations ir
    WHERE ir.id = p_reservation_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RESERVATION_NOT_FOUND';
    END IF;

    SELECT i.storage_point_id
    INTO v_storage_point_id
    FROM inventory i
    WHERE i.id = v_inventory_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
    END IF;

    PERFORM 1
    FROM storage_points sp
    WHERE sp.id = v_storage_point_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'STORAGE_POINT_NOT_FOUND';
    END IF;

    SELECT *
    INTO v_inventory
    FROM inventory i
    WHERE i.id = v_inventory_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
    END IF;

    IF v_inventory.storage_point_id <> v_storage_point_id THEN
        RAISE EXCEPTION 'INVENTORY_STORAGE_POINT_CHANGED';
    END IF;
    
    SELECT *
    INTO v_reservation
    FROM inventory_reservations
    WHERE id = p_reservation_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RESERVATION_NOT_FOUND';
    END IF;

    IF v_reservation.inventory_id <> v_inventory.id THEN
        RAISE EXCEPTION 'RESERVATION_INVENTORY_MISMATCH';
    END IF;

    v_remaining_reserved :=
        v_reservation.reserved_quantity
        - v_reservation.consumed_quantity
        - v_reservation.released_quantity;

    IF v_remaining_reserved < p_quantity THEN
        RAISE EXCEPTION 'INSUFFICIENT_REMAINING_RESERVATION';
    END IF;

    IF v_inventory.reserved_quantity < p_quantity THEN
        RAISE EXCEPTION 'INVENTORY_RESERVED_BALANCE_MISMATCH';
    END IF;

    UPDATE inventory
    SET
        reserved_quantity = reserved_quantity - p_quantity,
        updated_at = NOW()
    WHERE id = v_inventory.id;

    UPDATE inventory_reservations
    SET
        released_quantity = released_quantity + p_quantity,
        updated_at = NOW()
    WHERE id = p_reservation_id;

    INSERT INTO inventory_reservation_movements (
        reservation_id,
        movement_type,
        quantity,
        reference_type,
        reference_id,
        reason,
        created_by,
        operation_key
    )
    VALUES (
        p_reservation_id,
        'release',
        p_quantity,
        p_reference_type,
        p_reference_id,
        p_reason,
        p_user_id,
        p_operation_key
    );

    RETURN p_reservation_id;
END;
$$;


-- =========================================================
-- 2. REPLACE CLOSURE SALVAGE CANCELLATION
-- =========================================================

CREATE OR REPLACE FUNCTION cancel_closure_salvage_request(
    p_transfer_request_id UUID,
    p_user_id UUID,
    p_reason TEXT
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;
    v_reservation RECORD;
    v_remaining BIGINT;
    v_operation_key UUID;
BEGIN
    IF p_transfer_request_id IS NULL
       OR p_user_id IS NULL THEN
        RAISE EXCEPTION 'REQUIRED_ARGUMENT_MISSING';
    END IF;

    IF p_reason IS NULL
       OR LENGTH(BTRIM(p_reason)) NOT BETWEEN 1 AND 2000 THEN
        RAISE EXCEPTION 'CANCELLATION_REASON_REQUIRED';
    END IF;

    IF NOT user_can_approve_transfer_request(p_user_id) THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_APPROVAL_FORBIDDEN';
    END IF;

    SELECT
        id,
        request_type,
        status,
        created_by
    INTO v_request
    FROM transfer_requests
    WHERE id = p_transfer_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    IF v_request.request_type <> 'closure_salvage' THEN
        RAISE EXCEPTION 'NOT_A_CLOSURE_SALVAGE_REQUEST';
    END IF;

    IF v_request.status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION
            'ONLY_APPROVED_OR_IN_PROGRESS_REQUEST_CAN_BE_CANCELLED';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM inventory_reservations ir
        JOIN transfer_request_sources trs
            ON trs.id = ir.transfer_request_source_id
        JOIN transfer_request_items tri
            ON tri.id = trs.transfer_request_item_id
        WHERE tri.transfer_request_id = p_transfer_request_id
          AND ir.consumed_quantity > 0
    ) THEN
        RAISE EXCEPTION
            'CANNOT_CANCEL_REQUEST_WITH_CONSUMED_RESERVATIONS';
    END IF;

    INSERT INTO transfer_request_decisions (
        transfer_request_id,
        decision,
        reason,
        decided_by
    )
    VALUES (
        p_transfer_request_id,
        'cancelled',
        BTRIM(p_reason),
        p_user_id
    );

   
    FOR v_reservation IN
        SELECT
            ir.id,
            ir.reserved_quantity,
            ir.consumed_quantity,
            ir.released_quantity
        FROM inventory_reservations ir
        JOIN transfer_request_sources trs
            ON trs.id = ir.transfer_request_source_id
        JOIN transfer_request_items tri
            ON tri.id = trs.transfer_request_item_id
        WHERE tri.transfer_request_id = p_transfer_request_id
        ORDER BY ir.id
    LOOP
        v_remaining :=
            v_reservation.reserved_quantity::BIGINT
            - v_reservation.consumed_quantity::BIGINT
            - v_reservation.released_quantity::BIGINT;

        IF v_remaining < 0 THEN
            RAISE EXCEPTION 'INVALID_RESERVATION_BALANCE';
        END IF;

        IF v_remaining > 0 THEN
            v_operation_key := gen_random_uuid();

            PERFORM release_inventory_reservation(
                v_reservation.id,
                v_remaining::INTEGER,
                BTRIM(p_reason),
                'transfer_request',
                p_transfer_request_id,
                p_user_id,
                v_operation_key
            );
        END IF;
    END LOOP;

    UPDATE transfer_request_sources
    SET
        is_active = FALSE,
        updated_at = NOW()
    WHERE id IN (
        SELECT trs.id
        FROM transfer_request_sources trs
        JOIN transfer_request_items tri
            ON tri.id = trs.transfer_request_item_id
        WHERE tri.transfer_request_id = p_transfer_request_id
    );

    UPDATE transfer_requests
    SET
        status = 'cancelled',
        cancelled_at = NOW(),
        updated_at = NOW()
    WHERE id = p_transfer_request_id;

    INSERT INTO transfer_request_events (
        transfer_request_id,
        event_type,
        old_status,
        new_status,
        description,
        metadata,
        created_by
    )
    VALUES (
        p_transfer_request_id,
        'cancelled',
        v_request.status,
        'cancelled',
        BTRIM(p_reason),
        jsonb_build_object(
            'request_type', 'closure_salvage',
            'reservations_released', TRUE
        ),
        p_user_id
    );

    RETURN p_transfer_request_id;
END;
$$;


-- =========================================================
-- 3. VERIFY FUNCTION SIGNATURES
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.release_inventory_reservation(uuid,integer,text,text,uuid,uuid,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION 'RELEASE_INVENTORY_RESERVATION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.cancel_closure_salvage_request(uuid,uuid,text)'
    ) IS NULL THEN
        RAISE EXCEPTION 'CANCEL_CLOSURE_SALVAGE_REQUEST_NOT_FOUND';
    END IF;
END;
$$;