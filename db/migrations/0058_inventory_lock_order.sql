BEGIN;

-- =========================================================
-- 1. LOCK INVENTORY RESERVATION CONTEXT
--
-- Canonical order:
-- transfer requests
-- -> transfer request items
-- -> transfer request sources
-- -> storage points
-- -> inventory
-- -> reservations
-- -> journals.
--
-- This helper locks only the request context.
-- The calling operation locks storage points and inventory
-- afterwards, before locking reservation rows.
-- =========================================================

CREATE OR REPLACE FUNCTION public.lock_inventory_reservation_context(
    p_inventory_id UUID,
    p_reservation_releases JSONB DEFAULT '[]'::JSONB
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_entry JSONB;
    v_id UUID;
    v_inventory_id UUID;
BEGIN
    IF p_inventory_id IS NULL THEN
        RAISE EXCEPTION 'INVENTORY_ID_REQUIRED';
    END IF;

    IF p_reservation_releases IS NULL
       OR jsonb_typeof(p_reservation_releases) <> 'array' THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_RELEASES';
    END IF;

    -- Validate the complete payload before casting any values.
    FOR v_entry IN
        SELECT value
        FROM jsonb_array_elements(p_reservation_releases)
    LOOP
        IF jsonb_typeof(v_entry) <> 'object' THEN
            RAISE EXCEPTION 'INVALID_RESERVATION_RELEASE';
        END IF;

        IF jsonb_typeof(v_entry->'reservation_id') <> 'string'
           OR (v_entry->>'reservation_id') !~
              '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' THEN
            RAISE EXCEPTION 'INVALID_RESERVATION_ID';
        END IF;

        IF jsonb_typeof(v_entry->'quantity') <> 'number'
           OR (v_entry->>'quantity') !~ '^[1-9][0-9]*$'
           OR (v_entry->>'quantity')::NUMERIC > 2147483647 THEN
            RAISE EXCEPTION 'INVALID_RESERVATION_RELEASE_QUANTITY';
        END IF;
    END LOOP;

    -- One reservation may appear only once in a release payload.
    IF EXISTS (
        SELECT 1
        FROM jsonb_array_elements(p_reservation_releases) AS entry
        GROUP BY (entry->>'reservation_id')::UUID
        HAVING COUNT(*) > 1
    ) THEN
        RAISE EXCEPTION 'DUPLICATE_RESERVATION_RELEASE';
    END IF;

    -- Every requested reservation must belong to this inventory.
    IF EXISTS (
        SELECT 1
        FROM jsonb_array_elements(p_reservation_releases) AS entry
        LEFT JOIN public.inventory_reservations ir
            ON ir.id = (entry->>'reservation_id')::UUID
        WHERE ir.id IS NULL
           OR ir.inventory_id <> p_inventory_id
    ) THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_RELEASE';
    END IF;

    -- 1. Lock transfer requests in deterministic order.
    FOR v_id IN
        SELECT DISTINCT tri.transfer_request_id
        FROM jsonb_array_elements(p_reservation_releases) AS entry
        JOIN public.inventory_reservations ir
            ON ir.id = (entry->>'reservation_id')::UUID
        JOIN public.transfer_request_sources trs
            ON trs.id = ir.transfer_request_source_id
        JOIN public.transfer_request_items tri
            ON tri.id = trs.transfer_request_item_id
        ORDER BY tri.transfer_request_id
    LOOP
        PERFORM 1
        FROM public.transfer_requests
        WHERE id = v_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
        END IF;
    END LOOP;

    -- 2. Lock request items in deterministic order.
    FOR v_id IN
        SELECT DISTINCT trs.transfer_request_item_id
        FROM jsonb_array_elements(p_reservation_releases) AS entry
        JOIN public.inventory_reservations ir
            ON ir.id = (entry->>'reservation_id')::UUID
        JOIN public.transfer_request_sources trs
            ON trs.id = ir.transfer_request_source_id
        ORDER BY trs.transfer_request_item_id
    LOOP
        PERFORM 1
        FROM public.transfer_request_items
        WHERE id = v_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
        END IF;
    END LOOP;

    -- 3. Lock source allocations in deterministic order.
    FOR v_id IN
        SELECT DISTINCT trs.id
        FROM jsonb_array_elements(p_reservation_releases) AS entry
        JOIN public.inventory_reservations ir
            ON ir.id = (entry->>'reservation_id')::UUID
        JOIN public.transfer_request_sources trs
            ON trs.id = ir.transfer_request_source_id
        ORDER BY trs.id
    LOOP
        PERFORM 1
        FROM public.transfer_request_sources
        WHERE id = v_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
        END IF;
    END LOOP;

    -- Confirm that the inventory record still exists.
    SELECT i.id
    INTO v_inventory_id
    FROM public.inventory i
    WHERE i.id = p_inventory_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
    END IF;
END;
$$;


-- =========================================================
-- 2. RESERVE INVENTORY
--
-- Lock order:
-- request -> request item -> source
-- -> storage point -> inventory
-- -> reservation -> journal.
--
-- Independent blocks are already included in
-- inventory.blocked_quantity.
-- They must not be subtracted a second time.
--
-- Closure blocks are accounted for separately.
-- =========================================================

CREATE OR REPLACE FUNCTION public.reserve_inventory(
    p_transfer_request_source_id UUID,
    p_quantity INTEGER,
    p_user_id UUID,
    p_operation_key UUID
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_request_id UUID;
    v_request_status TEXT;

    v_source RECORD;
    v_point RECORD;
    v_inventory RECORD;
    v_reservation RECORD;
    v_existing RECORD;

    v_reserved_for_source BIGINT;
    v_available_quantity BIGINT;
    v_closure_blocked BIGINT;
BEGIN
    IF p_transfer_request_source_id IS NULL
       OR p_quantity IS NULL
       OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY';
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

    -- An identical retry returns the existing reservation.
    SELECT *
    INTO v_existing
    FROM public.inventory_reservation_movements
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.movement_type
                IS DISTINCT FROM 'reserve'
           OR v_existing.quantity
                IS DISTINCT FROM p_quantity
           OR v_existing.reference_type
                IS DISTINCT FROM 'transfer_request_source'
           OR v_existing.reference_id
                IS DISTINCT FROM p_transfer_request_source_id
           OR v_existing.created_by
                IS DISTINCT FROM p_user_id THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.reservation_id;
    END IF;

    -- Resolve the parent request without locking child rows.
    SELECT tri.transfer_request_id
    INTO v_request_id
    FROM public.transfer_request_sources trs
    JOIN public.transfer_request_items tri
        ON tri.id = trs.transfer_request_item_id
    WHERE trs.id = p_transfer_request_source_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    -- 1. Lock transfer request.
    SELECT
        tr.id,
        tr.status
    INTO
        v_request_id,
        v_request_status
    FROM public.transfer_requests tr
    WHERE tr.id = v_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    IF v_request_status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_RESERVABLE';
    END IF;

    -- 2. Lock request item.
    PERFORM 1
    FROM public.transfer_request_items tri
    JOIN public.transfer_request_sources trs
        ON trs.transfer_request_item_id = tri.id
    WHERE trs.id = p_transfer_request_source_id
      AND tri.transfer_request_id = v_request_id
    FOR UPDATE OF tri;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;

    -- 3. Lock source allocation and load its current data.
    SELECT
        trs.id,
        trs.transfer_request_item_id,
        trs.source_storage_point_id,
        trs.allocated_quantity,
        trs.is_active,
        trs.closure_block_id,
        trs.closure_inspection_id,
        tri.product_id,
        tr.status AS request_status,
        tr.request_type,
        tr.destination_storage_point_id,
        tr.storage_point_closure_id
    INTO v_source
    FROM public.transfer_request_sources trs
    JOIN public.transfer_request_items tri
        ON tri.id = trs.transfer_request_item_id
    JOIN public.transfer_requests tr
        ON tr.id = tri.transfer_request_id
    WHERE trs.id = p_transfer_request_source_id
      AND tri.transfer_request_id = v_request_id
    FOR UPDATE OF trs;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    IF NOT v_source.is_active THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_INACTIVE';
    END IF;

    IF v_source.request_status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_RESERVABLE';
    END IF;

    IF v_source.source_storage_point_id
       = v_source.destination_storage_point_id THEN
        RAISE EXCEPTION 'SOURCE_EQUALS_DESTINATION';
    END IF;

    -- 4. Lock storage point before inventory.
    SELECT
        sp.id,
        sp.status
    INTO v_point
    FROM public.storage_points sp
    WHERE sp.id = v_source.source_storage_point_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'STORAGE_POINT_NOT_FOUND';
    END IF;

    -- 5. Lock inventory.
    SELECT
        i.id,
        i.storage_point_id,
        i.product_id,
        i.quantity,
        i.reserved_quantity,
        i.blocked_quantity
    INTO v_inventory
    FROM public.inventory i
    WHERE i.storage_point_id = v_source.source_storage_point_id
      AND i.product_id = v_source.product_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
    END IF;

    -- Closed points may only supply approved closure salvage.
    IF v_point.status = 'closed'
       AND (
           v_source.request_type <> 'closure_salvage'
           OR v_source.closure_block_id IS NULL
           OR v_source.closure_inspection_id IS NULL
           OR v_source.storage_point_closure_id IS NULL
       ) THEN
        RAISE EXCEPTION 'STORAGE_POINT_CLOSED';
    END IF;

    -- Closure salvage must use an active closure block
    -- and a valid inspection for the same product and point.
    IF v_point.status = 'closed' THEN
        IF NOT EXISTS (
            SELECT 1
            FROM public.storage_point_closure_blocks cb
            JOIN public.storage_point_closure_cycles cc
                ON cc.id = cb.closure_cycle_id
            WHERE cb.id = v_source.closure_block_id
              AND cb.closure_id = v_source.storage_point_closure_id
              AND cb.storage_point_id = v_inventory.storage_point_id
              AND cb.product_id = v_inventory.product_id
              AND cc.reopened_at IS NULL
        ) THEN
            RAISE EXCEPTION 'INVALID_CLOSURE_BLOCK_SOURCE';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM public.storage_point_closure_inspections ci
            JOIN public.storage_point_closure_blocks cb
                ON cb.id = ci.closure_block_id
            JOIN public.storage_point_closure_cycles cc
                ON cc.id = cb.closure_cycle_id
            WHERE ci.id = v_source.closure_inspection_id
              AND ci.closure_block_id = v_source.closure_block_id
              AND ci.closure_cycle_id = cb.closure_cycle_id
              AND ci.suitable_quantity > 0
              AND cc.reopened_at IS NULL
        ) THEN
            RAISE EXCEPTION 'INVALID_CLOSURE_INSPECTION_SOURCE';
        END IF;
    ELSIF v_source.request_type = 'closure_salvage' THEN
        RAISE EXCEPTION 'CLOSURE_SOURCE_NOT_CLOSED';
    END IF;

    -- 6. Calculate the quantity already reserved for this source.
    SELECT COALESCE(
        SUM(
            ir.reserved_quantity::BIGINT
            - ir.consumed_quantity::BIGINT
            - ir.released_quantity::BIGINT
        ),
        0
    )
    INTO v_reserved_for_source
    FROM public.inventory_reservations ir
    WHERE ir.transfer_request_source_id =
        p_transfer_request_source_id;

    IF v_reserved_for_source + p_quantity
       > v_source.allocated_quantity THEN
        RAISE EXCEPTION 'RESERVATION_EXCEEDS_SOURCE_ALLOCATION';
    END IF;

    -- 7. Calculate effective availability.
    IF v_point.status <> 'closed' THEN
        v_closure_blocked :=
            public.get_storage_point_closure_blocked_quantity(
                v_inventory.storage_point_id,
                v_inventory.product_id
            );

        v_available_quantity :=
            v_inventory.quantity::BIGINT
            - v_inventory.reserved_quantity::BIGINT
            - v_inventory.blocked_quantity::BIGINT
            - COALESCE(v_closure_blocked, 0);

        IF v_available_quantity < p_quantity THEN
            RAISE EXCEPTION 'INSUFFICIENT_AVAILABLE_INVENTORY';
        END IF;
    END IF;

    -- 8. Lock or create reservation.
    SELECT *
    INTO v_reservation
    FROM public.inventory_reservations
    WHERE inventory_id = v_inventory.id
      AND transfer_request_source_id = p_transfer_request_source_id
    FOR UPDATE;

    IF NOT FOUND THEN
        INSERT INTO public.inventory_reservations (
            inventory_id,
            transfer_request_source_id,
            reserved_quantity,
            consumed_quantity,
            released_quantity,
            created_by
        )
        VALUES (
            v_inventory.id,
            p_transfer_request_source_id,
            p_quantity,
            0,
            0,
            p_user_id
        )
        RETURNING *
        INTO v_reservation;
    ELSE
        UPDATE public.inventory_reservations
        SET
            reserved_quantity = reserved_quantity + p_quantity,
            updated_at = NOW()
        WHERE id = v_reservation.id
        RETURNING *
        INTO v_reservation;
    END IF;

    UPDATE public.inventory
    SET
        reserved_quantity = reserved_quantity + p_quantity,
        updated_at = NOW()
    WHERE id = v_inventory.id;

    -- 9. Write the reservation journal entry.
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
        v_reservation.id,
        'reserve',
        p_quantity,
        'transfer_request_source',
        p_transfer_request_source_id,
        'Inventory reserved for transfer request',
        p_user_id,
        p_operation_key
    );

    RETURN v_reservation.id;
END;
$$;


-- =========================================================
-- 3. VERIFY REQUIRED FUNCTIONS AND TABLES
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.lock_inventory_reservation_context(uuid,jsonb)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'INVENTORY_RESERVATION_CONTEXT_LOCK_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.reserve_inventory(uuid,integer,uuid,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'RESERVE_INVENTORY_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.get_storage_point_closure_blocked_quantity(uuid,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'CLOSURE_BLOCKED_QUANTITY_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regclass('public.inventory_reservations') IS NULL
       OR to_regclass('public.inventory_reservation_movements') IS NULL
       OR to_regclass('public.transfer_request_sources') IS NULL
       OR to_regclass('public.transfer_request_items') IS NULL
       OR to_regclass('public.transfer_requests') IS NULL
       OR to_regclass('public.storage_points') IS NULL
       OR to_regclass('public.inventory') IS NULL THEN
        RAISE EXCEPTION
            'INVENTORY_RESERVATION_DEPENDENCY_TABLE_MISSING';
    END IF;
END;
$$;

COMMIT;
