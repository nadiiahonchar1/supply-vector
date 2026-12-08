
BEGIN;

-- =========================================================
-- 1. RELEASE INVENTORY RESERVATION
--
-- Canonical lock order:
-- transfer request
-- -> transfer request item
-- -> transfer request source
-- -> storage point
-- -> inventory
-- -> inventory reservation
-- =========================================================

CREATE OR REPLACE FUNCTION public.release_inventory_reservation(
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
    v_source RECORD;
    v_request_id UUID;
    v_item_id UUID;
    v_inventory_id UUID;
    v_storage_point_id UUID;
    v_remaining_reserved BIGINT;
BEGIN
    IF p_reservation_id IS NULL
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'REQUIRED_ARGUMENT_MISSING';
    END IF;

    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;

    IF NULLIF(BTRIM(p_reason), '') IS NULL THEN
        RAISE EXCEPTION 'RELEASE_REASON_REQUIRED';
    END IF;

    IF NULLIF(BTRIM(p_reference_type), '') IS NULL
       OR p_reference_id IS NULL THEN
        RAISE EXCEPTION 'RELEASE_REFERENCE_REQUIRED';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    -- Idempotency.
    SELECT *
    INTO v_existing
    FROM public.inventory_reservation_movements
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.movement_type <> 'release'
           OR v_existing.quantity <> p_quantity
           OR v_existing.reference_type
                IS DISTINCT FROM p_reference_type
           OR v_existing.reference_id
                IS DISTINCT FROM p_reference_id
           OR v_existing.reservation_id
                IS DISTINCT FROM p_reservation_id
           OR v_existing.reason
                IS DISTINCT FROM p_reason
           OR v_existing.created_by
                IS DISTINCT FROM p_user_id THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.reservation_id;
    END IF;

    -- Discover relationships without locking child records.
    SELECT
        ir.inventory_id,
        ir.transfer_request_source_id,
        trs.transfer_request_item_id,
        tri.transfer_request_id
    INTO
        v_inventory_id,
        v_source.id,
        v_item_id,
        v_request_id
    FROM public.inventory_reservations ir
    JOIN public.transfer_request_sources trs
        ON trs.id = ir.transfer_request_source_id
    JOIN public.transfer_request_items tri
        ON tri.id = trs.transfer_request_item_id
    WHERE ir.id = p_reservation_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RESERVATION_NOT_FOUND';
    END IF;

    -- 1. Transfer request.
    PERFORM 1
    FROM public.transfer_requests
    WHERE id = v_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    -- 2. Transfer request item.
    PERFORM 1
    FROM public.transfer_request_items
    WHERE id = v_item_id
      AND transfer_request_id = v_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;

    -- 3. Source allocation.
    SELECT
        trs.id,
        trs.transfer_request_item_id
    INTO v_source
    FROM public.transfer_request_sources trs
    WHERE trs.id = v_source.id
      AND trs.transfer_request_item_id = v_item_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    -- Discover storage point.
    SELECT i.storage_point_id
    INTO v_storage_point_id
    FROM public.inventory i
    WHERE i.id = v_inventory_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
    END IF;

    -- 4. Storage point.
    PERFORM 1
    FROM public.storage_points
    WHERE id = v_storage_point_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'STORAGE_POINT_NOT_FOUND';
    END IF;

    -- 5. Inventory.
    SELECT *
    INTO v_inventory
    FROM public.inventory
    WHERE id = v_inventory_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
    END IF;

    IF v_inventory.storage_point_id <> v_storage_point_id THEN
        RAISE EXCEPTION 'INVENTORY_STORAGE_POINT_CHANGED';
    END IF;

    -- 6. Reservation.
    SELECT *
    INTO v_reservation
    FROM public.inventory_reservations
    WHERE id = p_reservation_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RESERVATION_NOT_FOUND';
    END IF;

    IF v_reservation.inventory_id <> v_inventory.id
       OR v_reservation.transfer_request_source_id <> v_source.id THEN
        RAISE EXCEPTION 'RESERVATION_RELATIONSHIP_MISMATCH';
    END IF;

    v_remaining_reserved :=
        v_reservation.reserved_quantity::BIGINT
        - v_reservation.consumed_quantity::BIGINT
        - v_reservation.released_quantity::BIGINT;

    IF v_remaining_reserved < p_quantity THEN
        RAISE EXCEPTION 'INSUFFICIENT_REMAINING_RESERVATION';
    END IF;

    IF v_inventory.reserved_quantity < p_quantity THEN
        RAISE EXCEPTION 'INVENTORY_RESERVED_BALANCE_MISMATCH';
    END IF;

    UPDATE public.inventory
    SET
        reserved_quantity = reserved_quantity - p_quantity,
        updated_at = NOW()
    WHERE id = v_inventory.id;

    UPDATE public.inventory_reservations
    SET
        released_quantity = released_quantity + p_quantity,
        updated_at = NOW()
    WHERE id = p_reservation_id;

    INSERT INTO public.inventory_reservation_movements (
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
        BTRIM(p_reason),
        p_user_id,
        p_operation_key
    );

    RETURN p_reservation_id;
END;
$$;


-- =========================================================
-- 2. CANCEL CLOSURE SALVAGE REQUEST
--
-- Preserve received quantities.
-- Cancel only the remaining unreceived quantity.
-- Unresolved cargo prevents cancellation.
-- =========================================================

CREATE OR REPLACE FUNCTION public.cancel_closure_salvage_request(
    p_transfer_request_id UUID,
    p_user_id UUID,
    p_reason TEXT
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;
    v_item RECORD;
    v_balance RECORD;
    v_reservation_payload JSONB;

    v_cancel_quantity BIGINT;
    v_operation_key UUID;
    v_old_status TEXT;
    v_new_status TEXT;
BEGIN
    IF p_transfer_request_id IS NULL
       OR p_user_id IS NULL THEN
        RAISE EXCEPTION 'REQUIRED_ARGUMENT_MISSING';
    END IF;

    IF NULLIF(BTRIM(p_reason), '') IS NULL
       OR LENGTH(BTRIM(p_reason)) > 2000 THEN
        RAISE EXCEPTION 'CANCELLATION_REASON_REQUIRED';
    END IF;

    IF NOT public.user_can_approve_transfer_request(p_user_id) THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_APPROVAL_FORBIDDEN';
    END IF;

    -- 1. Lock request.
    SELECT
        id,
        request_type,
        status,
        created_by
    INTO v_request
    FROM public.transfer_requests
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

    IF v_request.created_by = p_user_id THEN
        RAISE EXCEPTION
            'REQUEST_CREATOR_CANNOT_CANCEL_OWN_REQUEST';
    END IF;

    -- 2. Lock all request items in deterministic order.
    PERFORM tri.id
    FROM public.transfer_request_items tri
    WHERE tri.transfer_request_id = p_transfer_request_id
    ORDER BY tri.id
    FOR UPDATE OF tri;

    -- 3. Lock all source allocations in deterministic order.
    PERFORM trs.id
    FROM public.transfer_request_sources trs
    JOIN public.transfer_request_items tri
        ON tri.id = trs.transfer_request_item_id
    WHERE tri.transfer_request_id = p_transfer_request_id
    ORDER BY trs.id
    FOR UPDATE OF trs;

    -- No unresolved cargo may remain.
    IF EXISTS (
        SELECT 1
        FROM public.transfer_request_items tri
        CROSS JOIN LATERAL
            public.get_transfer_request_item_execution_balance(tri.id) b
        WHERE tri.transfer_request_id = p_transfer_request_id
          AND b.unresolved_quantity <> 0
    ) THEN
        RAISE EXCEPTION
            'CANNOT_CANCEL_REQUEST_WITH_UNRESOLVED_CARGO';
    END IF;

    -- One immutable decision per request.
    INSERT INTO public.transfer_request_decisions (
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

    -- Cancel only remaining unreceived quantity.
    FOR v_item IN
        SELECT
            tri.id,
            tri.requested_quantity,
            tri.cancelled_quantity
        FROM public.transfer_request_items tri
        WHERE tri.transfer_request_id = p_transfer_request_id
        ORDER BY tri.id
    LOOP
        SELECT *
        INTO v_balance
        FROM public.get_transfer_request_item_execution_balance(
            v_item.id
        );

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
        END IF;

        IF v_balance.unresolved_quantity <> 0 THEN
            RAISE EXCEPTION
                'CANNOT_CANCEL_REQUEST_WITH_UNRESOLVED_CARGO';
        END IF;

        v_cancel_quantity :=
            v_balance.requested_quantity::BIGINT
            - v_balance.cancelled_quantity::BIGINT
            - v_balance.received_quantity::BIGINT;

        IF v_cancel_quantity < 0 THEN
            RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_ITEM_BALANCE';
        END IF;

        IF v_cancel_quantity = 0 THEN
            CONTINUE;
        END IF;

        -- Include only active reservation balances.
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'reservation_id', ir.id,
                    'quantity',
                    (
                        ir.reserved_quantity::BIGINT
                        - ir.consumed_quantity::BIGINT
                        - ir.released_quantity::BIGINT
                    )::INTEGER
                )
                ORDER BY ir.id
            ),
            '[]'::JSONB
        )
        INTO v_reservation_payload
        FROM public.inventory_reservations ir
        JOIN public.transfer_request_sources trs
            ON trs.id = ir.transfer_request_source_id
        WHERE trs.transfer_request_item_id = v_item.id
          AND ir.reserved_quantity::BIGINT
              > ir.consumed_quantity::BIGINT
                + ir.released_quantity::BIGINT;

        v_operation_key := gen_random_uuid();

        -- This function records cancellation attribution,
        -- releases selected reservations and writes immutable history.
        PERFORM public.cancel_transfer_request_quantity(
            v_item.id,
            v_cancel_quantity::INTEGER,
            v_reservation_payload,
            p_user_id,
            v_operation_key,
            BTRIM(p_reason)
        );
    END LOOP;

    -- Prevent any further use of these source allocations.
    UPDATE public.transfer_request_sources trs
    SET
        is_active = FALSE,
        updated_at = NOW()
    FROM public.transfer_request_items tri
    WHERE tri.id = trs.transfer_request_item_id
      AND tri.transfer_request_id = p_transfer_request_id
      AND trs.is_active = TRUE;

    v_old_status := v_request.status;

    -- Recalculate status instead of forcing "cancelled".
    -- If some quantity was already received, the request is
    -- partially fulfilled.
    PERFORM public.recalculate_transfer_request_status(
        p_transfer_request_id
    );

    SELECT tr.status
    INTO v_new_status
    FROM public.transfer_requests tr
    WHERE tr.id = p_transfer_request_id;

    INSERT INTO public.transfer_request_events (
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
        v_old_status,
        v_new_status,
        BTRIM(p_reason),
        jsonb_build_object(
            'request_type', 'closure_salvage',
            'remaining_reservations_released', TRUE,
            'unresolved_cargo', FALSE
        ),
        p_user_id
    );

    RETURN p_transfer_request_id;
END;
$$;


-- =========================================================
-- 3. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.release_inventory_reservation(uuid,integer,text,text,uuid,uuid,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'RELEASE_INVENTORY_RESERVATION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.cancel_closure_salvage_request(uuid,uuid,text)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'CANCEL_CLOSURE_SALVAGE_REQUEST_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.cancel_transfer_request_quantity(uuid,integer,jsonb,uuid,uuid,text)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'CANCEL_TRANSFER_REQUEST_QUANTITY_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.get_transfer_request_item_execution_balance(uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'REQUEST_ITEM_EXECUTION_BALANCE_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.recalculate_transfer_request_status(uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'RECALCULATE_TRANSFER_REQUEST_STATUS_NOT_FOUND';
    END IF;

    IF to_regclass('public.transfer_request_decisions') IS NULL
       OR to_regclass('public.transfer_request_events') IS NULL
       OR to_regclass('public.inventory_reservations') IS NULL
       OR to_regclass('public.inventory_reservation_movements') IS NULL THEN
        RAISE EXCEPTION
            'RESERVATION_RELEASE_DEPENDENCY_TABLE_MISSING';
    END IF;
END;
$$;

COMMIT;
