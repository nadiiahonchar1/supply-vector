BEGIN;


-- =========================================================
-- 1. INVENTORY MOVEMENT REFERENCES AND IDEMPOTENCY
-- =========================================================

ALTER TABLE inventory_movements
    ADD COLUMN IF NOT EXISTS inventory_id UUID;

-- The base schema already contains inventory_id.
-- This backfill also supports databases created from an
-- earlier version of the inventory schema.
UPDATE inventory_movements im
SET inventory_id = i.id
FROM inventory i
WHERE im.inventory_id IS NULL
  AND i.storage_point_id = im.storage_point_id
  AND i.product_id = im.product_id;

DO $$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM inventory_movements
        WHERE inventory_id IS NULL
    ) THEN
        RAISE EXCEPTION
            'INVENTORY_MOVEMENT_INVENTORY_BACKFILL_FAILED';
    END IF;
END;
$$;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint
        WHERE conname = 'fk_inventory_movements_inventory'
          AND conrelid = 'inventory_movements'::REGCLASS
    ) THEN
        ALTER TABLE inventory_movements
            ADD CONSTRAINT fk_inventory_movements_inventory
            FOREIGN KEY (inventory_id)
            REFERENCES inventory(id)
            ON DELETE RESTRICT;
    END IF;
END;
$$;

ALTER TABLE inventory_movements
    ALTER COLUMN inventory_id SET NOT NULL;

-- The original inventory_movements schema did not contain
-- operation_key, although receipt registration requires it.
ALTER TABLE inventory_movements
    ADD COLUMN IF NOT EXISTS operation_key UUID;

CREATE UNIQUE INDEX IF NOT EXISTS
    uq_inventory_movements_operation_key
ON inventory_movements (operation_key)
WHERE operation_key IS NOT NULL;

CREATE INDEX IF NOT EXISTS
    idx_inventory_movements_inventory_created
ON inventory_movements (
    inventory_id,
    created_at DESC
);


-- =========================================================
-- 2. RECEIPT IDEMPOTENCY
-- =========================================================

ALTER TABLE inventory_receipts
    ADD COLUMN IF NOT EXISTS operation_key UUID;

CREATE UNIQUE INDEX IF NOT EXISTS
    uq_inventory_receipts_operation_key
ON inventory_receipts (operation_key)
WHERE operation_key IS NOT NULL;


-- =========================================================
-- 3. ALLOW RECEIPT CONFIRMATION AT UNAVAILABLE POINTS
-- =========================================================

CREATE OR REPLACE FUNCTION confirm_storage_point_operation(
    p_storage_point_id UUID,
    p_operation_type TEXT,
    p_operation_key UUID,
    p_employee_id UUID,
    p_comment TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_point_status TEXT;
    v_existing RECORD;
    v_confirmation_id UUID;
BEGIN
    IF p_storage_point_id IS NULL
       OR p_operation_type IS NULL
       OR BTRIM(p_operation_type) = ''
       OR p_operation_key IS NULL
       OR p_employee_id IS NULL THEN
        RAISE EXCEPTION
            'INVALID_STORAGE_POINT_CONFIRMATION_ARGUMENTS';
    END IF;

    IF p_comment IS NOT NULL
       AND BTRIM(p_comment) = '' THEN
        RAISE EXCEPTION
            'INVALID_CONFIRMATION_COMMENT';
    END IF;

    IF p_operation_type NOT IN (
        'shipment_load',
        'shipment_unload',
        'shipment_receive',
        'shipment_return',
        'inventory_block',
        'inventory_unblock',
        'inventory_adjustment',
        'inventory_receipt'
    ) THEN
        RAISE EXCEPTION
            'UNSUPPORTED_PHYSICAL_OPERATION_TYPE';
    END IF;

    SELECT sp.status
    INTO v_point_status
    FROM storage_points sp
    WHERE sp.id = p_storage_point_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'STORAGE_POINT_NOT_FOUND';
    END IF;

    IF v_point_status <> 'unavailable' THEN
        RAISE EXCEPTION
            'CONFIRMATION_REQUIRES_UNAVAILABLE_STORAGE_POINT';
    END IF;

    -- One currently active responsible employee is sufficient.
    IF NOT EXISTS (
        SELECT 1
        FROM storage_point_responsibles spr
        JOIN employees e
            ON e.id = spr.employee_id
        WHERE spr.storage_point_id = p_storage_point_id
          AND spr.employee_id = p_employee_id
          AND spr.valid_from <= CURRENT_DATE
          AND (
              spr.valid_until IS NULL
              OR spr.valid_until >= CURRENT_DATE
          )
          AND e.is_active = TRUE
    ) THEN
        RAISE EXCEPTION
            'ACTIVE_STORAGE_POINT_RESPONSIBLE_REQUIRED';
    END IF;

    SELECT c.*
    INTO v_existing
    FROM storage_point_operation_confirmations c
    WHERE c.storage_point_id = p_storage_point_id
      AND c.operation_type = p_operation_type
      AND c.operation_key = p_operation_key
      AND c.confirmed_by = p_employee_id;

    IF FOUND THEN
        IF v_existing.comment IS DISTINCT FROM p_comment THEN
            RAISE EXCEPTION
                'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.id;
    END IF;

    INSERT INTO storage_point_operation_confirmations (
        storage_point_id,
        operation_type,
        operation_key,
        confirmed_by,
        comment
    )
    VALUES (
        p_storage_point_id,
        p_operation_type,
        p_operation_key,
        p_employee_id,
        p_comment
    )
    ON CONFLICT (
        storage_point_id,
        operation_type,
        operation_key,
        confirmed_by
    )
    DO NOTHING
    RETURNING id
    INTO v_confirmation_id;

    IF v_confirmation_id IS NULL THEN
        SELECT c.id, c.comment
        INTO v_existing
        FROM storage_point_operation_confirmations c
        WHERE c.storage_point_id = p_storage_point_id
          AND c.operation_type = p_operation_type
          AND c.operation_key = p_operation_key
          AND c.confirmed_by = p_employee_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION
                'STORAGE_POINT_CONFIRMATION_CREATION_FAILED';
        END IF;

        IF v_existing.comment IS DISTINCT FROM p_comment THEN
            RAISE EXCEPTION
                'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.id;
    END IF;

    RETURN v_confirmation_id;
END;
$$;


-- =========================================================
-- 4. VALIDATE RECEIPT INPUT
-- =========================================================

CREATE OR REPLACE FUNCTION validate_inventory_receipt_item_input(
    p_items JSONB
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_item JSONB;
    v_product_id UUID;
    v_quantity NUMERIC;
    v_supplier_name TEXT;
    v_comment TEXT;
BEGIN
    IF p_items IS NULL
       OR jsonb_typeof(p_items) <> 'array' THEN
        RAISE EXCEPTION 'INVALID_RECEIPT_ITEMS';
    END IF;

    IF jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'INVALID_RECEIPT_ITEMS';
    END IF;

    FOR v_item IN
        SELECT value
        FROM jsonb_array_elements(p_items)
    LOOP
        IF jsonb_typeof(v_item) <> 'object'
           OR NOT (v_item ? 'product_id')
           OR NOT (v_item ? 'quantity')
           OR jsonb_typeof(v_item->'product_id') <> 'string'
           OR jsonb_typeof(v_item->'quantity') <> 'number' THEN
            RAISE EXCEPTION 'INVALID_RECEIPT_ITEM';
        END IF;

        BEGIN
            v_product_id := (v_item->>'product_id')::UUID;
            v_quantity := (v_item->>'quantity')::NUMERIC;
        EXCEPTION
            WHEN invalid_text_representation
              OR numeric_value_out_of_range THEN
                RAISE EXCEPTION 'INVALID_RECEIPT_ITEM';
        END;

        IF v_product_id IS NULL
           OR v_quantity IS NULL
           OR v_quantity <= 0
           OR v_quantity <> TRUNC(v_quantity)
           OR v_quantity > 2147483647 THEN
            RAISE EXCEPTION 'INVALID_RECEIPT_ITEM';
        END IF;

        IF NOT (v_item ? 'supplier_name')
           OR jsonb_typeof(v_item->'supplier_name') <> 'string' THEN
            RAISE EXCEPTION 'RECEIPT_SUPPLIER_REQUIRED';
        END IF;

        v_supplier_name := NULLIF(
            BTRIM(v_item->>'supplier_name'),
            ''
        );

        IF v_supplier_name IS NULL THEN
            RAISE EXCEPTION 'RECEIPT_SUPPLIER_REQUIRED';
        END IF;

        IF LENGTH(v_supplier_name) > 300 THEN
            RAISE EXCEPTION 'RECEIPT_SUPPLIER_NAME_TOO_LONG';
        END IF;

        IF v_item ? 'comment'
           AND jsonb_typeof(v_item->'comment')
                NOT IN ('string', 'null') THEN
            RAISE EXCEPTION 'INVALID_RECEIPT_ITEM_COMMENT';
        END IF;

        v_comment := NULLIF(
            BTRIM(v_item->>'comment'),
            ''
        );

        IF LENGTH(COALESCE(v_comment, '')) > 2000 THEN
            RAISE EXCEPTION 'RECEIPT_ITEM_COMMENT_TOO_LONG';
        END IF;
    END LOOP;

    IF EXISTS (
        SELECT 1
        FROM jsonb_array_elements(p_items) AS item
        GROUP BY (item->>'product_id')::UUID
        HAVING COUNT(*) > 1
    ) THEN
        RAISE EXCEPTION 'DUPLICATE_RECEIPT_PRODUCT';
    END IF;
END;
$$;


-- =========================================================
-- 5. REGISTER INVENTORY RECEIPT
-- =========================================================

CREATE OR REPLACE FUNCTION register_inventory_receipt(
    p_storage_point_id UUID,
    p_receipt_number TEXT,
    p_created_by UUID,
    p_operation_key UUID,
    p_items JSONB,
    p_comment TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_storage_point RECORD;
    v_existing_receipt RECORD;
    v_receipt_id UUID;

    v_receipt_number TEXT;
    v_receipt_comment TEXT;

    v_item JSONB;
    v_product_id UUID;
    v_quantity INTEGER;
    v_supplier_name TEXT;
    v_item_comment TEXT;

    v_inventory RECORD;
    v_quantity_before INTEGER;

    v_item_operation_key UUID;
    v_item_operation_hash TEXT;

    v_expected_item_count BIGINT;
    v_existing_item_count BIGINT;
BEGIN
    IF p_storage_point_id IS NULL
       OR p_created_by IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'INVALID_RECEIPT_ARGUMENTS';
    END IF;

    v_receipt_number := NULLIF(
        BTRIM(p_receipt_number),
        ''
    );

    IF v_receipt_number IS NULL
       OR LENGTH(v_receipt_number) > 100 THEN
        RAISE EXCEPTION 'INVALID_RECEIPT_NUMBER';
    END IF;

    v_receipt_comment := NULLIF(
        BTRIM(p_comment),
        ''
    );

    IF LENGTH(COALESCE(v_receipt_comment, '')) > 2000 THEN
        RAISE EXCEPTION 'RECEIPT_COMMENT_TOO_LONG';
    END IF;

    PERFORM validate_inventory_receipt_item_input(p_items);

    IF NOT EXISTS (
        SELECT 1
        FROM users u
        WHERE u.id = p_created_by
          AND u.is_active = TRUE
          AND u.deleted_at IS NULL
    ) THEN
        RAISE EXCEPTION 'ACTIVE_USER_REQUIRED';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    SELECT *
    INTO v_existing_receipt
    FROM inventory_receipts
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing_receipt.storage_point_id
                IS DISTINCT FROM p_storage_point_id
           OR v_existing_receipt.receipt_number
                IS DISTINCT FROM v_receipt_number
           OR v_existing_receipt.created_by
                IS DISTINCT FROM p_created_by
           OR v_existing_receipt.comment
                IS DISTINCT FROM v_receipt_comment THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        SELECT COUNT(*)
        INTO v_expected_item_count
        FROM jsonb_array_elements(p_items);

        SELECT COUNT(*)
        INTO v_existing_item_count
        FROM inventory_receipt_items
        WHERE receipt_id = v_existing_receipt.id;

        IF v_expected_item_count <> v_existing_item_count THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        IF EXISTS (
            SELECT 1
            FROM jsonb_array_elements(p_items) AS item
            WHERE NOT EXISTS (
                SELECT 1
                FROM inventory_receipt_items ri
                WHERE ri.receipt_id = v_existing_receipt.id
                  AND ri.product_id = (item->>'product_id')::UUID
                  AND ri.quantity = (item->>'quantity')::INTEGER
                  AND ri.supplier_name =
                      BTRIM(item->>'supplier_name')
                  AND ri.comment IS NOT DISTINCT FROM
                      NULLIF(BTRIM(item->>'comment'), '')
            )
        ) THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing_receipt.id;
    END IF;

    -- Lock storage point before inventory rows.
    SELECT
        sp.id,
        sp.status
    INTO v_storage_point
    FROM storage_points sp
    WHERE sp.id = p_storage_point_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'STORAGE_POINT_NOT_FOUND';
    END IF;

    IF v_storage_point.status = 'closed' THEN
        RAISE EXCEPTION 'STORAGE_POINT_CLOSED';
    END IF;

    PERFORM assert_storage_point_physical_operation(
        p_storage_point_id,
        'inventory_receipt',
        p_operation_key
    );

    INSERT INTO inventory_receipts (
        storage_point_id,
        receipt_number,
        comment,
        created_by,
        operation_key
    )
    VALUES (
        p_storage_point_id,
        v_receipt_number,
        v_receipt_comment,
        p_created_by,
        p_operation_key
    )
    RETURNING id
    INTO v_receipt_id;

    -- Create missing inventory rows in deterministic order.
    FOR v_item IN
        SELECT value
        FROM jsonb_array_elements(p_items)
        ORDER BY (value->>'product_id')::UUID
    LOOP
        v_product_id := (v_item->>'product_id')::UUID;

        IF NOT EXISTS (
            SELECT 1
            FROM products
            WHERE id = v_product_id
        ) THEN
            RAISE EXCEPTION 'PRODUCT_NOT_FOUND';
        END IF;

        INSERT INTO inventory (
            storage_point_id,
            product_id,
            quantity,
            reserved_quantity,
            blocked_quantity
        )
        VALUES (
            p_storage_point_id,
            v_product_id,
            0,
            0,
            0
        )
        ON CONFLICT (storage_point_id, product_id)
        DO NOTHING;
    END LOOP;

    -- Register receipt items and inventory movements.
    FOR v_item IN
        SELECT value
        FROM jsonb_array_elements(p_items)
        ORDER BY (value->>'product_id')::UUID
    LOOP
        v_product_id := (v_item->>'product_id')::UUID;
        v_quantity := (v_item->>'quantity')::INTEGER;

        v_supplier_name := BTRIM(
            v_item->>'supplier_name'
        );

        v_item_comment := NULLIF(
            BTRIM(v_item->>'comment'),
            ''
        );

        SELECT *
        INTO v_inventory
        FROM inventory
        WHERE storage_point_id = p_storage_point_id
          AND product_id = v_product_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'INVENTORY_RECORD_NOT_FOUND';
        END IF;

        v_quantity_before := v_inventory.quantity;

        IF v_quantity_before > 2147483647 - v_quantity THEN
            RAISE EXCEPTION 'INVENTORY_QUANTITY_OVERFLOW';
        END IF;

        INSERT INTO inventory_receipt_items (
            receipt_id,
            product_id,
            supplier_name,
            quantity,
            comment
        )
        VALUES (
            v_receipt_id,
            v_product_id,
            v_supplier_name,
            v_quantity,
            v_item_comment
        );

        UPDATE inventory
        SET
            quantity = quantity + v_quantity,
            updated_at = NOW()
        WHERE id = v_inventory.id;

        -- Derive a stable key for each product movement.
        v_item_operation_hash := MD5(
            p_operation_key::TEXT
            || ':inventory_receipt:'
            || v_product_id::TEXT
        );

        v_item_operation_key := (
            SUBSTRING(v_item_operation_hash, 1, 8)
            || '-'
            || SUBSTRING(v_item_operation_hash, 9, 4)
            || '-'
            || SUBSTRING(v_item_operation_hash, 13, 4)
            || '-'
            || SUBSTRING(v_item_operation_hash, 17, 4)
            || '-'
            || SUBSTRING(v_item_operation_hash, 21, 12)
        )::UUID;

        INSERT INTO inventory_movements (
            inventory_id,
            storage_point_id,
            product_id,
            movement_type,
            quantity,
            quantity_before,
            quantity_after,
            reference_type,
            reference_id,
            reason,
            created_by,
            operation_key
        )
        VALUES (
            v_inventory.id,
            p_storage_point_id,
            v_product_id,
            'receipt',
            v_quantity,
            v_quantity_before,
            v_quantity_before + v_quantity,
            'inventory_receipt',
            v_receipt_id,
            'External inventory receipt: ' || v_supplier_name,
            p_created_by,
            v_item_operation_key
        );
    END LOOP;

    RETURN v_receipt_id;
END;
$$;


-- =========================================================
-- 6. RECEIPT HISTORY VIEW
-- =========================================================

CREATE OR REPLACE VIEW
    v_inventory_receipt_details
AS
SELECT
    r.id AS receipt_id,
    r.receipt_number,

    r.storage_point_id,
    sp.name AS storage_point_name,

    r.created_by,
    r.received_at,
    r.created_at,
    r.comment,

    ri.id AS receipt_item_id,
    ri.product_id,

    p.sku,
    p.name AS product_name,

    ri.supplier_name,
    ri.quantity,
    ri.comment AS item_comment

FROM inventory_receipts r

JOIN storage_points sp
    ON sp.id = r.storage_point_id

JOIN inventory_receipt_items ri
    ON ri.receipt_id = r.id

JOIN products p
    ON p.id = ri.product_id;


-- =========================================================
-- 7. RECEIPT HISTORY INDEXES
-- =========================================================

CREATE INDEX IF NOT EXISTS
    idx_inventory_receipt_items_receipt_product
ON inventory_receipt_items (
    receipt_id,
    product_id
);

CREATE INDEX IF NOT EXISTS
    idx_inventory_receipts_point_received
ON inventory_receipts (
    storage_point_id,
    received_at DESC
);


-- =========================================================
-- 8. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.register_inventory_receipt(uuid,text,uuid,uuid,jsonb,text)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'REGISTER_INVENTORY_RECEIPT_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.assert_storage_point_physical_operation(uuid,text,uuid)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'STORAGE_POINT_PHYSICAL_OPERATION_GUARD_NOT_FOUND';
    END IF;

    IF to_regprocedure(
        'public.confirm_storage_point_operation(uuid,text,uuid,uuid,text)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'STORAGE_POINT_CONFIRMATION_FUNCTION_NOT_FOUND';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_attribute
        WHERE attrelid = 'inventory_movements'::REGCLASS
          AND attname = 'operation_key'
          AND NOT attisdropped
    ) THEN
        RAISE EXCEPTION
            'INVENTORY_MOVEMENT_OPERATION_KEY_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.v_inventory_receipt_details'
    ) IS NULL THEN
        RAISE EXCEPTION
            'INVENTORY_RECEIPT_DETAILS_VIEW_NOT_FOUND';
    END IF;
END;
$$;

COMMIT;
