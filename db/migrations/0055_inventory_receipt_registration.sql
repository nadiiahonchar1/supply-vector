-- =========================================================
-- 1. RECEIPT IDEMPOTENCY
-- =========================================================

ALTER TABLE inventory_receipts
    ADD COLUMN IF NOT EXISTS operation_key UUID;

CREATE UNIQUE INDEX IF NOT EXISTS
    uq_inventory_receipts_operation_key
ON inventory_receipts (operation_key)
WHERE operation_key IS NOT NULL;


-- =========================================================
-- 2. VALIDATE RECEIPT INPUT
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
BEGIN
    IF p_items IS NULL
       OR jsonb_typeof(p_items) <> 'array'
       OR jsonb_array_length(p_items) = 0 THEN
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

        IF NULLIF(BTRIM(v_item->>'supplier_name'), '') IS NULL THEN
            RAISE EXCEPTION 'RECEIPT_SUPPLIER_REQUIRED';
        END IF;

        IF LENGTH(v_item->>'supplier_name') > 300 THEN
            RAISE EXCEPTION 'RECEIPT_SUPPLIER_NAME_TOO_LONG';
        END IF;

        IF LENGTH(COALESCE(v_item->>'comment', '')) > 2000 THEN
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
-- 3. REGISTER INVENTORY RECEIPT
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

    v_item JSONB;
    v_product_id UUID;
    v_quantity INTEGER;
    v_supplier_name TEXT;
    v_item_comment TEXT;

    v_inventory RECORD;
    v_receipt_item_id UUID;

    v_quantity_before INTEGER;
    v_item_operation_key UUID;

    v_expected_item_count BIGINT;
    v_existing_item_count BIGINT;
BEGIN
 
    IF p_storage_point_id IS NULL
       OR p_created_by IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'INVALID_RECEIPT_ARGUMENTS';
    END IF;

    IF p_receipt_number IS NULL
       OR BTRIM(p_receipt_number) = ''
       OR LENGTH(p_receipt_number) > 100 THEN
        RAISE EXCEPTION 'INVALID_RECEIPT_NUMBER';
    END IF;

    IF p_comment IS NOT NULL
       AND LENGTH(p_comment) > 2000 THEN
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
                IS DISTINCT FROM p_receipt_number
           OR v_existing_receipt.created_by
                IS DISTINCT FROM p_created_by
           OR v_existing_receipt.comment
                IS DISTINCT FROM p_comment THEN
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
            FROM jsonb_array_elements(p_items) item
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

    IF v_storage_point.status = 'unavailable' THEN
        RAISE EXCEPTION 'STORAGE_POINT_APPROVAL_REQUIRED';
    END IF;

    INSERT INTO inventory_receipts (
        storage_point_id,
        receipt_number,
        comment,
        created_by,
        operation_key
    )
    VALUES (
        p_storage_point_id,
        BTRIM(p_receipt_number),
        NULLIF(BTRIM(p_comment), ''),
        p_created_by,
        p_operation_key
    )
    RETURNING id
    INTO v_receipt_id;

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

    FOR v_item IN
        SELECT value
        FROM jsonb_array_elements(p_items)
        ORDER BY (value->>'product_id')::UUID
    LOOP
        v_product_id := (v_item->>'product_id')::UUID;
        v_quantity := (v_item->>'quantity')::INTEGER;
        v_supplier_name := BTRIM(v_item->>'supplier_name');
        v_item_comment := NULLIF(BTRIM(v_item->>'comment'), '');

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
        )
        RETURNING id
        INTO v_receipt_item_id;

        UPDATE inventory
        SET
            quantity = quantity + v_quantity,
            updated_at = NOW()
        WHERE id = v_inventory.id;

        v_item_operation_key := (
            SUBSTRING(
                MD5(
                    p_operation_key::TEXT
                    || ':receipt:'
                    || v_product_id::TEXT
                ),
                1, 8
            )
            || '-'
            || SUBSTRING(
                MD5(
                    p_operation_key::TEXT
                    || ':receipt:'
                    || v_product_id::TEXT
                ),
                9, 4
            )
            || '-'
            || SUBSTRING(
                MD5(
                    p_operation_key::TEXT
                    || ':receipt:'
                    || v_product_id::TEXT
                ),
                13, 4
            )
            || '-'
            || SUBSTRING(
                MD5(
                    p_operation_key::TEXT
                    || ':receipt:'
                    || v_product_id::TEXT
                ),
                17, 4
            )
            || '-'
            || SUBSTRING(
                MD5(
                    p_operation_key::TEXT
                    || ':receipt:'
                    || v_product_id::TEXT
                ),
                21, 12
            )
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
-- 4. RECEIPT HISTORY VIEW
-- =========================================================

CREATE OR REPLACE VIEW v_inventory_receipt_details AS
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
-- 5. RECEIPT HISTORY INDEXES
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