
BEGIN;

-- =========================================================
-- 1. VALIDATE INVENTORY RESERVATION SOURCE
-- =========================================================

CREATE OR REPLACE FUNCTION validate_inventory_reservation_source()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_source RECORD;
    v_inventory RECORD;
    v_closure RECORD;
    v_inspection RECORD;
    v_source_reserved BIGINT;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'INVENTORY_RESERVATION_CANNOT_BE_DELETED';
    END IF;

    IF NEW.transfer_request_source_id IS NULL
       OR NEW.inventory_id IS NULL THEN
        RAISE EXCEPTION 'RESERVATION_SOURCE_REQUIRED';
    END IF;

    IF NEW.reserved_quantity IS NULL
       OR NEW.reserved_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_QUANTITY';
    END IF;

    IF NEW.consumed_quantity < 0
       OR NEW.released_quantity < 0
       OR NEW.consumed_quantity + NEW.released_quantity
          > NEW.reserved_quantity THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_BALANCE';
    END IF;

    IF TG_OP = 'INSERT'
       AND (
           NEW.consumed_quantity <> 0
           OR NEW.released_quantity <> 0
       ) THEN
        RAISE EXCEPTION 'NEW_RESERVATION_COUNTERS_MUST_BE_ZERO';
    END IF;

    IF TG_OP = 'UPDATE' THEN
        IF NEW.inventory_id IS DISTINCT FROM OLD.inventory_id
           OR NEW.transfer_request_source_id
              IS DISTINCT FROM OLD.transfer_request_source_id THEN
            RAISE EXCEPTION 'RESERVATION_IDENTITY_IMMUTABLE';
        END IF;

        IF NEW.reserved_quantity < OLD.reserved_quantity
           OR NEW.consumed_quantity < OLD.consumed_quantity
           OR NEW.released_quantity < OLD.released_quantity THEN
            RAISE EXCEPTION 'RESERVATION_COUNTERS_CANNOT_DECREASE';
        END IF;
    END IF;

    SELECT
        trs.id,
        trs.transfer_request_item_id,
        trs.source_storage_point_id,
        trs.allocated_quantity,
        trs.is_active,
        trs.closure_block_id,
        trs.closure_inspection_id,
        tri.product_id,
        tr.request_type,
        tr.storage_point_closure_id,
        tr.destination_storage_point_id,
        tr.status AS request_status
    INTO v_source
    FROM transfer_request_sources trs
    JOIN transfer_request_items tri
      ON tri.id = trs.transfer_request_item_id
    JOIN transfer_requests tr
      ON tr.id = tri.transfer_request_id
    WHERE trs.id = NEW.transfer_request_source_id
    FOR KEY SHARE OF trs, tri, tr;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    IF NOT v_source.is_active THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_INACTIVE';
    END IF;

    IF v_source.request_status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_APPROVED';
    END IF;

    SELECT COALESCE(
        SUM(
            r.reserved_quantity::BIGINT
            - r.released_quantity::BIGINT
        ),
        0
    )
    INTO v_source_reserved
    FROM inventory_reservations r
    WHERE r.transfer_request_source_id = NEW.transfer_request_source_id
      AND (TG_OP = 'INSERT' OR r.id <> NEW.id);

    v_source_reserved :=
        v_source_reserved
        + NEW.reserved_quantity::BIGINT
        - NEW.released_quantity::BIGINT;

    IF v_source_reserved > v_source.allocated_quantity THEN
        RAISE EXCEPTION 'RESERVATION_EXCEEDS_SOURCE_ALLOCATION';
    END IF;

    SELECT
        i.id,
        i.storage_point_id,
        i.product_id
    INTO v_inventory
    FROM inventory i
    WHERE i.id = NEW.inventory_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_NOT_FOUND';
    END IF;

    IF v_inventory.storage_point_id
           IS DISTINCT FROM v_source.source_storage_point_id
       OR v_inventory.product_id
           IS DISTINCT FROM v_source.product_id THEN
        RAISE EXCEPTION 'RESERVATION_INVENTORY_SOURCE_MISMATCH';
    END IF;

    IF v_inventory.storage_point_id
       = v_source.destination_storage_point_id THEN
        RAISE EXCEPTION 'SOURCE_EQUALS_DESTINATION';
    END IF;

    IF v_source.request_type = 'standard' THEN

        IF v_source.storage_point_closure_id IS NOT NULL
           OR v_source.closure_block_id IS NOT NULL
           OR v_source.closure_inspection_id IS NOT NULL THEN
            RAISE EXCEPTION
                'STANDARD_REQUEST_CANNOT_USE_CLOSURE_SOURCE';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM storage_points sp
            WHERE sp.id = v_source.source_storage_point_id
              AND sp.status <> 'closed'
        ) THEN
            RAISE EXCEPTION
                'CLOSED_STORAGE_POINT_REQUIRES_SALVAGE_REQUEST';
        END IF;

    ELSIF v_source.request_type = 'closure_salvage' THEN

        IF v_source.storage_point_closure_id IS NULL
           OR v_source.closure_block_id IS NULL
           OR v_source.closure_inspection_id IS NULL THEN
            RAISE EXCEPTION 'CLOSURE_SALVAGE_SOURCE_REQUIRED';
        END IF;

        SELECT
            cb.id,
            cb.storage_point_id,
            cb.product_id,
            cb.inventory_id,
            cb.closure_cycle_id,
            cb.initial_quantity,
            cb.released_quantity
        INTO v_closure
        FROM storage_point_closure_blocks cb
        WHERE cb.id = v_source.closure_block_id
        FOR KEY SHARE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'CLOSURE_BLOCK_NOT_FOUND';
        END IF;

        -- The request field now references a closure cycle.
        IF v_closure.closure_cycle_id
               IS DISTINCT FROM v_source.storage_point_closure_id
           OR v_closure.storage_point_id
               IS DISTINCT FROM v_source.source_storage_point_id
           OR v_closure.product_id
               IS DISTINCT FROM v_source.product_id
           OR v_closure.inventory_id
               IS DISTINCT FROM NEW.inventory_id THEN
            RAISE EXCEPTION
                'CLOSURE_RESERVATION_SOURCE_MISMATCH';
        END IF;

        IF v_closure.initial_quantity <= v_closure.released_quantity THEN
            RAISE EXCEPTION 'CLOSURE_BLOCK_HAS_NO_REMAINING_QUANTITY';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM storage_point_closure_cycles cc
            WHERE cc.id = v_closure.closure_cycle_id
              AND cc.storage_point_id = v_closure.storage_point_id
              AND cc.reopened_at IS NULL
        ) THEN
            RAISE EXCEPTION 'CLOSURE_CYCLE_NOT_ACTIVE';
        END IF;

        SELECT
            ci.id,
            ci.closure_block_id,
            ci.closure_cycle_id,
            ci.inspected_quantity,
            ci.suitable_quantity
        INTO v_inspection
        FROM storage_point_closure_inspections ci
        WHERE ci.id = v_source.closure_inspection_id
          AND ci.closure_block_id = v_closure.id
          AND ci.closure_cycle_id = v_closure.closure_cycle_id
        FOR KEY SHARE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'CLOSURE_INSPECTION_NOT_FOUND';
        END IF;

        IF v_inspection.suitable_quantity IS NULL
           OR v_inspection.suitable_quantity < 0
           OR v_inspection.inspected_quantity IS NULL
           OR v_inspection.suitable_quantity
              > v_inspection.inspected_quantity THEN
            RAISE EXCEPTION 'INVALID_INSPECTION_SUITABLE_QUANTITY';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM storage_points sp
            WHERE sp.id = v_source.source_storage_point_id
              AND sp.status = 'closed'
        ) THEN
            RAISE EXCEPTION 'CLOSURE_SOURCE_NOT_CLOSED';
        END IF;

    ELSE
        RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_TYPE';
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS a_inventory_reservation_source_guard
ON inventory_reservations;

CREATE TRIGGER a_inventory_reservation_source_guard
BEFORE INSERT OR UPDATE OR DELETE
ON inventory_reservations
FOR EACH ROW
EXECUTE FUNCTION validate_inventory_reservation_source();


-- =========================================================
-- 2. VALIDATE RESERVATION BALANCE AND AVAILABILITY
-- =========================================================

CREATE OR REPLACE FUNCTION validate_inventory_reservation_closure()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_inventory RECORD;
    v_source RECORD;
    v_closure RECORD;
    v_inspection RECORD;

    v_new_remaining BIGINT;
    v_old_remaining BIGINT;

    v_other_reserved BIGINT;
    v_closure_blocked BIGINT;

    v_block_committed BIGINT;
    v_inspection_committed BIGINT;
    v_inspection_released BIGINT;

    v_new_committed BIGINT;
    v_old_committed BIGINT;
BEGIN
    SELECT
        i.id,
        i.storage_point_id,
        i.product_id,
        i.quantity,
        i.reserved_quantity,
        i.blocked_quantity,
        sp.status AS storage_point_status
    INTO v_inventory
    FROM inventory i
    JOIN storage_points sp
      ON sp.id = i.storage_point_id
    WHERE i.id = NEW.inventory_id
    FOR UPDATE OF i, sp;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
    END IF;

    v_new_remaining :=
        NEW.reserved_quantity::BIGINT
        - NEW.consumed_quantity::BIGINT
        - NEW.released_quantity::BIGINT;

    v_new_committed :=
        NEW.reserved_quantity::BIGINT
        - NEW.released_quantity::BIGINT;

    IF v_new_remaining < 0 OR v_new_committed < 0 THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_BALANCE';
    END IF;

    IF TG_OP = 'UPDATE' THEN
        v_old_remaining :=
            OLD.reserved_quantity::BIGINT
            - OLD.consumed_quantity::BIGINT
            - OLD.released_quantity::BIGINT;

        v_old_committed :=
            OLD.reserved_quantity::BIGINT
            - OLD.released_quantity::BIGINT;
    ELSE
        v_old_remaining := 0;
        v_old_committed := 0;
    END IF;

    SELECT COALESCE(
        SUM(
            r.reserved_quantity::BIGINT
            - r.consumed_quantity::BIGINT
            - r.released_quantity::BIGINT
        ),
        0
    )
    INTO v_other_reserved
    FROM inventory_reservations r
    WHERE r.inventory_id = NEW.inventory_id
      AND (TG_OP = 'INSERT' OR r.id <> NEW.id);

    IF v_inventory.storage_point_status = 'closed' THEN

        SELECT
            trs.id,
            trs.closure_block_id,
            trs.closure_inspection_id,
            tr.request_type
        INTO v_source
        FROM transfer_request_sources trs
        JOIN transfer_request_items tri
          ON tri.id = trs.transfer_request_item_id
        JOIN transfer_requests tr
          ON tr.id = tri.transfer_request_id
        WHERE trs.id = NEW.transfer_request_source_id
          AND trs.is_active = TRUE
        FOR KEY SHARE OF trs, tri, tr;

        IF NOT FOUND
           OR v_source.request_type <> 'closure_salvage'
           OR v_source.closure_block_id IS NULL
           OR v_source.closure_inspection_id IS NULL THEN
            RAISE EXCEPTION
                'RESERVATION_NOT_ALLOWED_FOR_CLOSED_STORAGE_POINT';
        END IF;

        IF TG_OP = 'UPDATE'
           AND v_new_remaining > v_old_remaining THEN
            RAISE EXCEPTION
                'CLOSED_POINT_RESERVATION_CANNOT_INCREASE';
        END IF;

        SELECT
            cb.id,
            cb.initial_quantity,
            cb.released_quantity,
            cb.closure_cycle_id,
            cb.inventory_id
        INTO v_closure
        FROM storage_point_closure_blocks cb
        WHERE cb.id = v_source.closure_block_id
        FOR UPDATE;

        IF NOT FOUND
           OR v_closure.inventory_id <> NEW.inventory_id THEN
            RAISE EXCEPTION 'CLOSURE_BLOCK_NOT_FOUND';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM storage_point_closure_cycles cc
            WHERE cc.id = v_closure.closure_cycle_id
              AND cc.reopened_at IS NULL
        ) THEN
            RAISE EXCEPTION 'CLOSURE_CYCLE_NOT_ACTIVE';
        END IF;

        SELECT
            ci.id,
            ci.suitable_quantity
        INTO v_inspection
        FROM storage_point_closure_inspections ci
        WHERE ci.id = v_source.closure_inspection_id
          AND ci.closure_block_id = v_closure.id
          AND ci.closure_cycle_id = v_closure.closure_cycle_id
        FOR KEY SHARE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'CLOSURE_INSPECTION_NOT_FOUND';
        END IF;

        SELECT COALESCE(
            SUM(
                r.reserved_quantity::BIGINT
                - r.released_quantity::BIGINT
            ),
            0
        )
        INTO v_block_committed
        FROM inventory_reservations r
        JOIN transfer_request_sources trs
          ON trs.id = r.transfer_request_source_id
        WHERE trs.closure_block_id = v_closure.id
          AND (TG_OP = 'INSERT' OR r.id <> NEW.id);

        SELECT COALESCE(
            SUM(
                r.reserved_quantity::BIGINT
                - r.released_quantity::BIGINT
            ),
            0
        )
        INTO v_inspection_committed
        FROM inventory_reservations r
        JOIN transfer_request_sources trs
          ON trs.id = r.transfer_request_source_id
        WHERE trs.closure_inspection_id = v_inspection.id
          AND (TG_OP = 'INSERT' OR r.id <> NEW.id);

        SELECT COALESCE(SUM(m.quantity), 0)
        INTO v_inspection_released
        FROM storage_point_closure_block_movements m
        WHERE m.inspection_id = v_inspection.id
          AND m.movement_type = 'release';

        v_block_committed :=
            v_block_committed + v_new_committed - v_old_committed;

        v_inspection_committed :=
            v_inspection_committed + v_new_committed - v_old_committed;

        IF v_block_committed >
           v_closure.initial_quantity::BIGINT
           - v_closure.released_quantity::BIGINT THEN
            RAISE EXCEPTION 'INSUFFICIENT_CLOSURE_BLOCK_QUANTITY';
        END IF;

        IF v_inspection_committed >
           v_inspection.suitable_quantity::BIGINT
           - v_inspection_released THEN
            RAISE EXCEPTION 'INSUFFICIENT_INSPECTED_SALVAGE_QUANTITY';
        END IF;

        RETURN NEW;
    END IF;

    v_closure_blocked :=
        get_storage_point_closure_blocked_quantity(
            v_inventory.storage_point_id,
            v_inventory.product_id
        );

    -- inventory.blocked_quantity already includes independent
    -- inventory_blocks. Do not subtract those blocks again.
    IF v_other_reserved + v_new_remaining >
       v_inventory.quantity::BIGINT
       - v_inventory.blocked_quantity::BIGINT
       - v_closure_blocked THEN
        RAISE EXCEPTION
            'INSUFFICIENT_EFFECTIVE_INVENTORY_FOR_RESERVATION';
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS inventory_reservation_closure_guard
ON inventory_reservations;

CREATE TRIGGER inventory_reservation_closure_guard
BEFORE INSERT OR UPDATE
ON inventory_reservations
FOR EACH ROW
EXECUTE FUNCTION validate_inventory_reservation_closure();


-- =========================================================
-- 3. RESERVE INVENTORY
-- =========================================================

CREATE OR REPLACE FUNCTION reserve_inventory(
    p_transfer_request_source_id UUID,
    p_quantity INTEGER,
    p_user_id UUID,
    p_operation_key UUID
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;
    v_source RECORD;
    v_inventory RECORD;
    v_reservation RECORD;
    v_existing RECORD;

    v_reserved_for_source BIGINT;
    v_available_quantity BIGINT;
    v_closure_blocked BIGINT;
    v_reservation_id UUID;
BEGIN
    IF p_transfer_request_source_id IS NULL
       OR p_quantity IS NULL
       OR p_quantity <= 0
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_ARGUMENTS';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    SELECT *
    INTO v_existing
    FROM inventory_reservation_movements
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.movement_type <> 'reserve'
           OR v_existing.quantity <> p_quantity
           OR v_existing.reference_type
              IS DISTINCT FROM 'transfer_request_source'
           OR v_existing.reference_id
              IS DISTINCT FROM p_transfer_request_source_id
           OR v_existing.created_by <> p_user_id THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.reservation_id;
    END IF;

    -- Request first.
    SELECT tr.*
    INTO v_request
    FROM transfer_requests tr
    JOIN transfer_request_items tri
      ON tri.transfer_request_id = tr.id
    JOIN transfer_request_sources trs
      ON trs.transfer_request_item_id = tri.id
    WHERE trs.id = p_transfer_request_source_id
    FOR UPDATE OF tr;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    -- Then source allocation.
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
    FROM transfer_request_sources trs
    JOIN transfer_request_items tri
      ON tri.id = trs.transfer_request_item_id
    JOIN transfer_requests tr
      ON tr.id = tri.transfer_request_id
    WHERE trs.id = p_transfer_request_source_id
      AND tr.id = v_request.id
    FOR UPDATE OF trs;

    IF NOT FOUND OR NOT v_source.is_active THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_INACTIVE';
    END IF;

    IF v_source.request_status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_RESERVABLE';
    END IF;

    IF v_source.source_storage_point_id =
       v_source.destination_storage_point_id THEN
        RAISE EXCEPTION 'SOURCE_EQUALS_DESTINATION';
    END IF;

    -- Point before inventory.
    PERFORM 1
    FROM storage_points
    WHERE id = v_source.source_storage_point_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'STORAGE_POINT_NOT_FOUND';
    END IF;

    SELECT
        i.id,
        i.storage_point_id,
        i.product_id,
        i.quantity,
        i.reserved_quantity,
        i.blocked_quantity,
        sp.status AS storage_point_status
    INTO v_inventory
    FROM inventory i
    JOIN storage_points sp
      ON sp.id = i.storage_point_id
    WHERE i.storage_point_id = v_source.source_storage_point_id
      AND i.product_id = v_source.product_id
    FOR UPDATE OF i;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
    END IF;

    IF v_inventory.storage_point_status = 'closed'
       AND (
           v_source.request_type <> 'closure_salvage'
           OR v_source.closure_block_id IS NULL
           OR v_source.closure_inspection_id IS NULL
       ) THEN
        RAISE EXCEPTION 'STORAGE_POINT_CLOSED';
    END IF;

    SELECT COALESCE(
        SUM(
            ir.reserved_quantity::BIGINT
            - ir.released_quantity::BIGINT
        ),
        0
    )
    INTO v_reserved_for_source
    FROM inventory_reservations ir
    WHERE ir.transfer_request_source_id = p_transfer_request_source_id;

    IF v_reserved_for_source + p_quantity >
       v_source.allocated_quantity THEN
        RAISE EXCEPTION 'RESERVATION_EXCEEDS_SOURCE_ALLOCATION';
    END IF;

    IF v_inventory.storage_point_status <> 'closed' THEN

        v_closure_blocked :=
            get_storage_point_closure_blocked_quantity(
                v_inventory.storage_point_id,
                v_inventory.product_id
            );

        -- blocked_quantity already accounts for independent blocks.
        v_available_quantity :=
            v_inventory.quantity::BIGINT
            - v_inventory.reserved_quantity::BIGINT
            - v_inventory.blocked_quantity::BIGINT
            - v_closure_blocked;

        IF v_available_quantity < p_quantity THEN
            RAISE EXCEPTION 'INSUFFICIENT_AVAILABLE_INVENTORY';
        END IF;
    ELSE
        -- Closed-point salvage is constrained by the inspected
        -- closure block and inspection in the reservation trigger.
        IF v_source.request_type <> 'closure_salvage' THEN
            RAISE EXCEPTION 'CLOSED_POINT_REQUIRES_SALVAGE_REQUEST';
        END IF;
    END IF;

    SELECT *
    INTO v_reservation
    FROM inventory_reservations
    WHERE inventory_id = v_inventory.id
      AND transfer_request_source_id = p_transfer_request_source_id
    FOR UPDATE;

    IF NOT FOUND THEN
        INSERT INTO inventory_reservations (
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
        UPDATE inventory_reservations
        SET
            reserved_quantity = reserved_quantity + p_quantity,
            updated_at = NOW()
        WHERE id = v_reservation.id
        RETURNING *
        INTO v_reservation;
    END IF;

    UPDATE inventory
    SET
        reserved_quantity = reserved_quantity + p_quantity,
        updated_at = NOW()
    WHERE id = v_inventory.id;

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
-- 4. APPROVE TRANSFER REQUEST AND RESERVE ALL SOURCES
-- =========================================================

CREATE OR REPLACE FUNCTION approve_transfer_request(
    p_transfer_request_id UUID,
    p_user_id UUID,
    p_operation_key UUID,
    p_comment TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;
    v_existing RECORD;
    v_approval_id UUID;
    v_source RECORD;
BEGIN
    IF p_transfer_request_id IS NULL
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'REQUIRED_APPROVAL_ARGUMENT_MISSING';
    END IF;

    IF p_comment IS NOT NULL
       AND LENGTH(BTRIM(p_comment)) > 2000 THEN
        RAISE EXCEPTION 'APPROVAL_COMMENT_TOO_LONG';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    SELECT *
    INTO v_existing
    FROM transfer_request_approvals
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.transfer_request_id <> p_transfer_request_id
           OR v_existing.decision <> 'approved'
           OR v_existing.decided_by <> p_user_id
           OR v_existing.comment
              IS DISTINCT FROM NULLIF(BTRIM(p_comment), '') THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.id;
    END IF;

    IF NOT user_can_approve_transfer_request(p_user_id) THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_APPROVAL_FORBIDDEN';
    END IF;

    SELECT *
    INTO v_request
    FROM transfer_requests
    WHERE id = p_transfer_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    IF v_request.status <> 'pending' THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_PENDING';
    END IF;

    IF v_request.created_by = p_user_id THEN
        RAISE EXCEPTION 'REQUEST_CREATOR_CANNOT_APPROVE_OWN_REQUEST';
    END IF;

    IF v_request.priority = 'urgent'
       AND v_request.urgent_approval_status <> 'approved' THEN
        RAISE EXCEPTION 'URGENT_PRIORITY_APPROVAL_REQUIRED';
    END IF;

    PERFORM validate_transfer_request_for_approval(
        p_transfer_request_id
    );

    IF v_request.request_type = 'closure_salvage' THEN

        IF v_request.storage_point_closure_id IS NULL THEN
            RAISE EXCEPTION 'INVALID_CLOSURE_SALVAGE_REQUEST';
        END IF;

        IF EXISTS (
            SELECT 1
            FROM transfer_request_sources trs
            JOIN transfer_request_items tri
              ON tri.id = trs.transfer_request_item_id
            WHERE tri.transfer_request_id = p_transfer_request_id
              AND trs.is_active = TRUE
              AND (
                  trs.closure_block_id IS NULL
                  OR trs.closure_inspection_id IS NULL
              )
        ) THEN
            RAISE EXCEPTION 'CLOSURE_SALVAGE_SOURCE_REQUIRED';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM transfer_request_sources trs
            JOIN transfer_request_items tri
              ON tri.id = trs.transfer_request_item_id
            JOIN storage_point_closure_blocks cb
              ON cb.id = trs.closure_block_id
            JOIN storage_point_closure_inspections ci
              ON ci.id = trs.closure_inspection_id
             AND ci.closure_block_id = cb.id
             AND ci.closure_cycle_id = cb.closure_cycle_id
            JOIN storage_point_closure_cycles cc
              ON cc.id = cb.closure_cycle_id
            WHERE tri.transfer_request_id = p_transfer_request_id
              AND trs.is_active = TRUE
              AND cb.closure_cycle_id =
                  v_request.storage_point_closure_id
              AND cc.reopened_at IS NULL
        ) THEN
            RAISE EXCEPTION 'CLOSURE_SALVAGE_SOURCES_REQUIRED';
        END IF;

    ELSIF v_request.request_type <> 'standard' THEN
        RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_TYPE';
    END IF;

    INSERT INTO transfer_request_approvals (
        transfer_request_id,
        decision,
        comment,
        decided_by,
        operation_key
    )
    VALUES (
        p_transfer_request_id,
        'approved',
        NULLIF(BTRIM(p_comment), ''),
        p_user_id,
        p_operation_key
    )
    RETURNING id
    INTO v_approval_id;

    UPDATE transfer_requests
    SET
        status = 'approved',
        approved_at = NOW(),
        updated_at = NOW()
    WHERE id = p_transfer_request_id;

    -- Lock all active sources deterministically.
    PERFORM trs.id
    FROM transfer_request_sources trs
    JOIN transfer_request_items tri
      ON tri.id = trs.transfer_request_item_id
    WHERE tri.transfer_request_id = p_transfer_request_id
      AND trs.is_active = TRUE
    ORDER BY trs.id
    FOR UPDATE OF trs;

    -- Lock storage points before inventory rows.
    PERFORM sp.id
    FROM storage_points sp
    JOIN transfer_request_sources trs
      ON trs.source_storage_point_id = sp.id
    JOIN transfer_request_items tri
      ON tri.id = trs.transfer_request_item_id
     AND tri.transfer_request_id = p_transfer_request_id
    WHERE trs.is_active = TRUE
    ORDER BY sp.id
    FOR UPDATE OF sp;

    PERFORM i.id
    FROM inventory i
    JOIN transfer_request_sources trs
      ON trs.source_storage_point_id = i.storage_point_id
    JOIN transfer_request_items tri
      ON tri.id = trs.transfer_request_item_id
     AND tri.product_id = i.product_id
     AND tri.transfer_request_id = p_transfer_request_id
    WHERE trs.is_active = TRUE
    ORDER BY i.id
    FOR UPDATE OF i;

    FOR v_source IN
        SELECT
            trs.id,
            trs.allocated_quantity
        FROM transfer_request_sources trs
        JOIN transfer_request_items tri
          ON tri.id = trs.transfer_request_item_id
        WHERE tri.transfer_request_id = p_transfer_request_id
          AND trs.is_active = TRUE
        ORDER BY trs.id
    LOOP
        PERFORM reserve_inventory(
            v_source.id,
            v_source.allocated_quantity,
            p_user_id,
            gen_random_uuid()
        );
    END LOOP;

    RETURN v_approval_id;
END;
$$;

COMMIT;
