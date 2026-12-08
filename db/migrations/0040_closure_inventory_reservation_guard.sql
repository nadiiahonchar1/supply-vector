
BEGIN;

-- =========================================================
-- 1. REMOVE THE OLD AUTOMATIC CLOSURE FLOW
-- =========================================================

DROP TRIGGER IF EXISTS storage_point_start_closure_cycle
ON storage_points;

DROP TRIGGER IF EXISTS storage_point_create_closure_cycle
ON storage_points;

DROP FUNCTION IF EXISTS handle_storage_point_closure();

DROP FUNCTION IF EXISTS start_storage_point_closure_cycle(UUID);


-- =========================================================
-- 2. VALIDATE AUTHORIZED STORAGE POINT CLOSURE
-- =========================================================

CREATE OR REPLACE FUNCTION guard_storage_point_closure_transition()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_actor_id UUID;
    v_reason TEXT;
BEGIN
    IF NEW.status = 'closed'
       AND OLD.status <> 'closed' THEN

        v_actor_id := NULLIF(
            current_setting('app.storage_point_closure_actor', TRUE),
            ''
        )::UUID;

        v_reason := NULLIF(
            current_setting('app.storage_point_closure_reason', TRUE),
            ''
        );

        IF v_actor_id IS NULL
           OR NEW.updated_by IS DISTINCT FROM v_actor_id
           OR v_reason IS NULL
           OR BTRIM(v_reason) = '' THEN
            RAISE EXCEPTION
                'USE_CLOSE_STORAGE_POINT_FUNCTION';
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS storage_point_closure_transition_guard
ON storage_points;

CREATE TRIGGER storage_point_closure_transition_guard
BEFORE UPDATE OF status
ON storage_points
FOR EACH ROW
EXECUTE FUNCTION guard_storage_point_closure_transition();


-- =========================================================
-- 3. CREATE A CLOSURE CYCLE AND SNAPSHOT AVAILABLE STOCK
-- =========================================================

CREATE OR REPLACE FUNCTION start_storage_point_closure_cycle(
    p_storage_point_id UUID,
    p_user_id UUID,
    p_closure_reason TEXT
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_cycle_id UUID;
    v_status TEXT;
    v_inventory RECORD;
    v_initial_quantity BIGINT;
    v_existing_closure_quantity BIGINT;
BEGIN
    IF p_storage_point_id IS NULL
       OR p_user_id IS NULL THEN
        RAISE EXCEPTION 'INVALID_CLOSURE_ARGUMENTS';
    END IF;

    IF p_closure_reason IS NULL
       OR BTRIM(p_closure_reason) = ''
       OR LENGTH(p_closure_reason) > 2000 THEN
        RAISE EXCEPTION 'CLOSURE_REASON_REQUIRED';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM users
        WHERE id = p_user_id
          AND is_active = TRUE
          AND deleted_at IS NULL
    ) THEN
        RAISE EXCEPTION 'ACTIVE_USER_REQUIRED';
    END IF;

    -- The storage point must be locked before inventory rows.
    SELECT status
    INTO v_status
    FROM storage_points
    WHERE id = p_storage_point_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'STORAGE_POINT_NOT_FOUND';
    END IF;

    IF v_status <> 'closed' THEN
        RAISE EXCEPTION 'STORAGE_POINT_MUST_BE_CLOSED';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM storage_point_closure_cycles
        WHERE storage_point_id = p_storage_point_id
          AND reopened_at IS NULL
    ) THEN
        RAISE EXCEPTION 'ACTIVE_CLOSURE_CYCLE_ALREADY_EXISTS';
    END IF;

    -- Do not start another closure while an older snapshot
    -- still contains unreleased stock.
    IF EXISTS (
        SELECT 1
        FROM storage_point_closure_blocks cb
        JOIN storage_point_closure_cycles cc
          ON cc.id = cb.closure_cycle_id
        WHERE cb.storage_point_id = p_storage_point_id
          AND cc.reopened_at IS NOT NULL
          AND cb.initial_quantity > cb.released_quantity
    ) THEN
        RAISE EXCEPTION
            'PREVIOUS_CLOSURE_BLOCKS_REMAIN_UNRELEASED';
    END IF;

    INSERT INTO storage_point_closure_cycles (
        storage_point_id,
        closed_at,
        closed_by,
        closure_reason
    )
    VALUES (
        p_storage_point_id,
        NOW(),
        p_user_id,
        BTRIM(p_closure_reason)
    )
    RETURNING id INTO v_cycle_id;

    -- Inventory rows are locked in a deterministic order.
    FOR v_inventory IN
        SELECT
            i.id,
            i.storage_point_id,
            i.product_id,
            i.quantity,
            i.reserved_quantity,
            i.blocked_quantity
        FROM inventory i
        WHERE i.storage_point_id = p_storage_point_id
        ORDER BY i.id
        FOR UPDATE
    LOOP
        SELECT COALESCE(
            SUM(
                cb.initial_quantity::BIGINT
                - cb.released_quantity::BIGINT
            ),
            0
        )
        INTO v_existing_closure_quantity
        FROM storage_point_closure_blocks cb
        WHERE cb.inventory_id = v_inventory.id
          AND cb.initial_quantity > cb.released_quantity;

        -- blocked_quantity already includes independent inventory
        -- blocks. Do not subtract those blocks a second time.
        v_initial_quantity := GREATEST(
            v_inventory.quantity::BIGINT
            - v_inventory.reserved_quantity::BIGINT
            - v_inventory.blocked_quantity::BIGINT
            - v_existing_closure_quantity,
            0
        );

        IF v_initial_quantity > 0 THEN
            INSERT INTO storage_point_closure_blocks (
                closure_id,
                closure_cycle_id,
                storage_point_id,
                inventory_id,
                product_id,
                initial_quantity,
                released_quantity,
                created_by
            )
            VALUES (
                NULL,
                v_cycle_id,
                v_inventory.storage_point_id,
                v_inventory.id,
                v_inventory.product_id,
                v_initial_quantity,
                0,
                p_user_id
            );
        END IF;
    END LOOP;

    RETURN v_cycle_id;
END;
$$;


-- =========================================================
-- 4. ATOMIC STORAGE POINT CLOSURE
-- =========================================================

CREATE OR REPLACE FUNCTION close_storage_point(
    p_storage_point_id UUID,
    p_user_id UUID,
    p_closure_reason TEXT
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_old_status TEXT;
    v_cycle_id UUID;
    v_now TIMESTAMPTZ := NOW();
BEGIN
    IF p_storage_point_id IS NULL
       OR p_user_id IS NULL THEN
        RAISE EXCEPTION 'INVALID_CLOSURE_ARGUMENTS';
    END IF;

    IF p_closure_reason IS NULL
       OR BTRIM(p_closure_reason) = ''
       OR LENGTH(p_closure_reason) > 2000 THEN
        RAISE EXCEPTION 'CLOSURE_REASON_REQUIRED';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM users
        WHERE id = p_user_id
          AND is_active = TRUE
          AND deleted_at IS NULL
    ) THEN
        RAISE EXCEPTION 'ACTIVE_USER_REQUIRED';
    END IF;

    -- Lock the point before changing its status or inventory.
    SELECT status
    INTO v_old_status
    FROM storage_points
    WHERE id = p_storage_point_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'STORAGE_POINT_NOT_FOUND';
    END IF;

    IF v_old_status = 'closed' THEN
        RAISE EXCEPTION 'STORAGE_POINT_ALREADY_CLOSED';
    END IF;

    -- The transition guard accepts this update only when the
    -- actor and reason were set by this function.
    PERFORM set_config(
        'app.storage_point_closure_actor',
        p_user_id::TEXT,
        TRUE
    );

    PERFORM set_config(
        'app.storage_point_closure_reason',
        BTRIM(p_closure_reason),
        TRUE
    );

    UPDATE storage_points
    SET
        status = 'closed',
        updated_by = p_user_id,
        updated_at = v_now
    WHERE id = p_storage_point_id;

    v_cycle_id := start_storage_point_closure_cycle(
        p_storage_point_id,
        p_user_id,
        p_closure_reason
    );

    INSERT INTO storage_point_status_history (
        storage_point_id,
        old_status,
        new_status,
        changed_by,
        reason,
        closure_cycle_id,
        created_at
    )
    VALUES (
        p_storage_point_id,
        v_old_status,
        'closed',
        p_user_id,
        BTRIM(p_closure_reason),
        v_cycle_id,
        v_now
    );

    -- Clear the transaction-local context after the authorized
    -- transition has been completed.
    PERFORM set_config(
        'app.storage_point_closure_actor',
        '',
        TRUE
    );

    PERFORM set_config(
        'app.storage_point_closure_reason',
        '',
        TRUE
    );

    RETURN v_cycle_id;
END;
$$;


-- =========================================================
-- 5. VALIDATE INVENTORY RESERVATIONS AGAINST CLOSURE BLOCKS
-- =========================================================

CREATE OR REPLACE FUNCTION validate_inventory_reservation_closure()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_storage_point_id UUID;
    v_point_status TEXT;
    v_inventory RECORD;

    v_reserved_total BIGINT;
    v_new_remaining BIGINT;
    v_old_remaining BIGINT;
    v_closure_blocked BIGINT;
    v_available BIGINT;
BEGIN
    IF NEW.inventory_id IS NULL THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_REQUIRED';
    END IF;

    IF TG_OP = 'UPDATE'
       AND OLD.inventory_id IS DISTINCT FROM NEW.inventory_id THEN
        RAISE EXCEPTION 'RESERVATION_INVENTORY_CANNOT_CHANGE';
    END IF;

    IF NEW.reserved_quantity IS NULL
       OR NEW.consumed_quantity IS NULL
       OR NEW.released_quantity IS NULL
       OR NEW.reserved_quantity < 0
       OR NEW.consumed_quantity < 0
       OR NEW.released_quantity < 0 THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_QUANTITIES';
    END IF;

    v_new_remaining :=
        NEW.reserved_quantity::BIGINT
        - NEW.consumed_quantity::BIGINT
        - NEW.released_quantity::BIGINT;

    IF v_new_remaining < 0 THEN
        RAISE EXCEPTION 'INVALID_RESERVATION_BALANCE';
    END IF;

    IF TG_OP = 'UPDATE' THEN
        v_old_remaining :=
            OLD.reserved_quantity::BIGINT
            - OLD.consumed_quantity::BIGINT
            - OLD.released_quantity::BIGINT;
    ELSE
        v_old_remaining := 0;
    END IF;

    -- Resolve the point, then lock point -> inventory.
    SELECT storage_point_id
    INTO v_storage_point_id
    FROM inventory
    WHERE id = NEW.inventory_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
    END IF;

    SELECT status
    INTO v_point_status
    FROM storage_points
    WHERE id = v_storage_point_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'STORAGE_POINT_NOT_FOUND';
    END IF;

    SELECT
        id,
        storage_point_id,
        product_id,
        quantity,
        blocked_quantity
    INTO v_inventory
    FROM inventory
    WHERE id = NEW.inventory_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
    END IF;

    IF v_point_status = 'closed' THEN
        IF TG_OP = 'INSERT' THEN
            RAISE EXCEPTION
                'RESERVATION_NOT_ALLOWED_FOR_CLOSED_STORAGE_POINT';
        END IF;

        -- Existing reservations may only be reduced/released.
        IF NEW.reserved_quantity <> OLD.reserved_quantity
           OR NEW.consumed_quantity <> OLD.consumed_quantity
           OR NEW.released_quantity < OLD.released_quantity
           OR v_new_remaining > v_old_remaining THEN
            RAISE EXCEPTION
                'ONLY_RESERVATION_RELEASE_ALLOWED_FOR_CLOSED_STORAGE_POINT';
        END IF;

        RETURN NEW;
    END IF;

    -- The inventory row lock serializes concurrent reservation
    -- changes for this inventory record.
    SELECT COALESCE(
        SUM(
            r.reserved_quantity::BIGINT
            - r.consumed_quantity::BIGINT
            - r.released_quantity::BIGINT
        ),
        0
    )
    INTO v_reserved_total
    FROM inventory_reservations r
    WHERE r.inventory_id = NEW.inventory_id
      AND (
          TG_OP = 'INSERT'
          OR r.id <> NEW.id
      );

    v_reserved_total := v_reserved_total + v_new_remaining;

    v_closure_blocked :=
        get_storage_point_closure_blocked_quantity(
            v_inventory.storage_point_id,
            v_inventory.product_id
        );

    -- blocked_quantity includes independent blocks.
    -- Closure-cycle blocks are accounted for separately.
    v_available := GREATEST(
        v_inventory.quantity::BIGINT
        - v_inventory.blocked_quantity::BIGINT
        - v_closure_blocked,
        0
    );

    IF v_reserved_total > v_available THEN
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
-- 6. IMMUTABLE CLOSURE CYCLE HISTORY
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_closure_cycle_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION
            'CLOSURE_CYCLE_HISTORY_CANNOT_BE_DELETED';
    END IF;

    IF OLD.storage_point_id IS DISTINCT FROM NEW.storage_point_id
       OR OLD.closed_at IS DISTINCT FROM NEW.closed_at
       OR OLD.closed_by IS DISTINCT FROM NEW.closed_by
       OR OLD.closure_reason IS DISTINCT FROM NEW.closure_reason
       OR OLD.created_at IS DISTINCT FROM NEW.created_at THEN
        RAISE EXCEPTION
            'CLOSURE_CYCLE_ORIGINAL_DATA_IS_IMMUTABLE';
    END IF;

    IF OLD.reopened_at IS NOT NULL
       OR OLD.reopened_by IS NOT NULL
       OR OLD.reopening_reason IS NOT NULL THEN
        RAISE EXCEPTION 'CLOSURE_CYCLE_ALREADY_REOPENED';
    END IF;

    IF NEW.reopened_at IS NULL
       OR NEW.reopened_by IS NULL
       OR NEW.reopening_reason IS NULL
       OR BTRIM(NEW.reopening_reason) = '' THEN
        RAISE EXCEPTION
            'INVALID_CLOSURE_CYCLE_REOPENING_DATA';
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS storage_point_closure_cycle_immutable
ON storage_point_closure_cycles;

CREATE TRIGGER storage_point_closure_cycle_immutable
BEFORE UPDATE OR DELETE
ON storage_point_closure_cycles
FOR EACH ROW
EXECUTE FUNCTION prevent_closure_cycle_mutation();


-- =========================================================
-- 7. CLOSURE BLOCK INTEGRITY VIEW
-- =========================================================

CREATE OR REPLACE VIEW v_storage_point_closure_integrity AS
SELECT
    cb.id AS closure_block_id,

    cb.closure_id,
    cb.closure_cycle_id,

    cb.storage_point_id,
    cb.inventory_id,
    cb.product_id,

    cb.initial_quantity,
    cb.released_quantity,

    (
        cb.initial_quantity::BIGINT
        - cb.released_quantity::BIGINT
    ) AS remaining_quantity,

    CASE
        WHEN cb.initial_quantity <= 0 THEN FALSE
        WHEN cb.released_quantity < 0 THEN FALSE
        WHEN cb.released_quantity > cb.initial_quantity THEN FALSE
        WHEN cc.id IS NULL THEN FALSE
        WHEN cc.storage_point_id <> cb.storage_point_id THEN FALSE
        WHEN i.id IS NULL THEN FALSE
        WHEN i.storage_point_id <> cb.storage_point_id THEN FALSE
        WHEN i.product_id <> cb.product_id THEN FALSE
        ELSE TRUE
    END AS is_valid

FROM storage_point_closure_blocks cb

LEFT JOIN storage_point_closure_cycles cc
    ON cc.id = cb.closure_cycle_id

LEFT JOIN inventory i
    ON i.id = cb.inventory_id;


COMMIT;
