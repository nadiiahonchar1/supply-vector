-- =========================================================
-- 1. CLOSURE SALVAGE CARGO DISPOSITIONS
-- =========================================================

CREATE TABLE closure_salvage_cargo_dispositions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    transfer_request_item_id UUID NOT NULL
        REFERENCES transfer_request_items(id)
        ON DELETE RESTRICT,

    shipment_item_id UUID NOT NULL
        REFERENCES shipment_items(id)
        ON DELETE RESTRICT,

    operation_key UUID NOT NULL UNIQUE,

    disposition_type TEXT NOT NULL
        CHECK (
            disposition_type IN (
                'return',
                'loss',
                'writeoff'
            )
        ),

    quantity INTEGER NOT NULL
        CHECK (quantity > 0),

    destination_storage_point_id UUID
        REFERENCES storage_points(id)
        ON DELETE RESTRICT,

    return_disposition TEXT,

    reason TEXT NOT NULL
        CHECK (
            LENGTH(BTRIM(reason)) BETWEEN 1 AND 100
        ),

    accounting_act_number TEXT,

    responsible_user_id UUID NOT NULL
        REFERENCES users(id)
        ON DELETE RESTRICT,

    created_by UUID NOT NULL
        REFERENCES users(id)
        ON DELETE RESTRICT,

    comment TEXT,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT chk_closure_salvage_disposition_return
        CHECK (
            (
                disposition_type = 'return'
                AND destination_storage_point_id IS NOT NULL
                AND return_disposition IN ('available', 'blocked')
                AND accounting_act_number IS NULL
            )
            OR
            (
                disposition_type IN ('loss', 'writeoff')
                AND destination_storage_point_id IS NULL
                AND return_disposition IS NULL
                AND (
                    disposition_type <> 'writeoff'
                    OR NULLIF(BTRIM(accounting_act_number), '') IS NOT NULL
                )
                AND (
                    disposition_type <> 'loss'
                    OR accounting_act_number IS NULL
                )
            )
        ),

    CONSTRAINT chk_closure_salvage_accounting_act_length
        CHECK (
            accounting_act_number IS NULL
            OR LENGTH(BTRIM(accounting_act_number)) <= 100
        ),

    CONSTRAINT chk_closure_salvage_comment_length
        CHECK (
            comment IS NULL
            OR LENGTH(comment) <= 2000
        )
);

CREATE INDEX idx_closure_salvage_dispositions_request_item
    ON closure_salvage_cargo_dispositions (
        transfer_request_item_id,
        created_at DESC
    );

CREATE INDEX idx_closure_salvage_dispositions_shipment_item
    ON closure_salvage_cargo_dispositions (
        shipment_item_id,
        created_at DESC
    );


-- =========================================================
-- 2. VALIDATE DISPOSITION OWNERSHIP
-- =========================================================

CREATE OR REPLACE FUNCTION validate_closure_salvage_disposition()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;
    v_shipment_item RECORD;
BEGIN
    -- This trigger validates ownership only.
    -- It deliberately does not acquire row locks.
    -- Physical execution obtains locks in the canonical order.

    SELECT
        si.id,
        si.product_id,
        si.transfer_request_source_id,
        si.shipment_id,
        s.status AS shipment_status,
        trs.transfer_request_item_id,
        trs.transfer_request_id
    INTO v_shipment_item
    FROM shipment_items si
    JOIN shipments s
        ON s.id = si.shipment_id
    JOIN transfer_request_sources trs
        ON trs.id = si.transfer_request_source_id
    WHERE si.id = NEW.shipment_item_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_ITEM_NOT_FOUND';
    END IF;

    SELECT
        tr.id,
        tr.request_type,
        tr.status,
        tri.product_id
    INTO v_request
    FROM transfer_request_items tri
    JOIN transfer_requests tr
        ON tr.id = tri.transfer_request_id
    WHERE tri.id = NEW.transfer_request_item_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;

    IF v_request.request_type <> 'closure_salvage' THEN
        RAISE EXCEPTION 'NOT_A_CLOSURE_SALVAGE_REQUEST';
    END IF;

    IF v_request.status NOT IN ('approved', 'in_progress') THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_EXECUTABLE';
    END IF;

    IF v_shipment_item.transfer_request_item_id
       IS DISTINCT FROM NEW.transfer_request_item_id THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_ITEM_MISMATCH';
    END IF;

    IF v_shipment_item.transfer_request_id
       IS DISTINCT FROM v_request.id THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_MISMATCH';
    END IF;

    IF v_shipment_item.product_id
       IS DISTINCT FROM v_request.product_id THEN
        RAISE EXCEPTION 'SHIPMENT_PRODUCT_MISMATCH';
    END IF;

    IF v_shipment_item.shipment_status <> 'in_transit' THEN
        RAISE EXCEPTION 'SHIPMENT_NOT_IN_TRANSIT';
    END IF;

    IF NEW.disposition_type = 'return' THEN
        IF NOT EXISTS (
            SELECT 1
            FROM storage_points sp
            WHERE sp.id = NEW.destination_storage_point_id
              AND sp.status <> 'closed'
        ) THEN
            RAISE EXCEPTION 'RETURN_STORAGE_POINT_NOT_AVAILABLE';
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_validate_closure_salvage_disposition
BEFORE INSERT
ON closure_salvage_cargo_dispositions
FOR EACH ROW
EXECUTE FUNCTION validate_closure_salvage_disposition();


-- =========================================================
-- 3. IMMUTABLE DISPOSITION HISTORY
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_closure_salvage_disposition_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'CLOSURE_SALVAGE_DISPOSITION_IMMUTABLE';
END;
$$;

CREATE TRIGGER trg_closure_salvage_dispositions_immutable
BEFORE UPDATE OR DELETE
ON closure_salvage_cargo_dispositions
FOR EACH ROW
EXECUTE FUNCTION prevent_closure_salvage_disposition_mutation();


-- =========================================================
-- 4. REQUIRE A MATCHING DISPOSITION FOR PHYSICAL OPERATIONS
-- =========================================================

CREATE OR REPLACE FUNCTION validate_closure_salvage_cargo_operation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;
    v_disposition RECORD;
BEGIN
    IF NEW.operation_type NOT IN ('return', 'loss', 'writeoff') THEN
        RETURN NEW;
    END IF;

    SELECT
        tr.id,
        tr.request_type,
        tri.id AS transfer_request_item_id
    INTO v_request
    FROM shipment_items si
    JOIN transfer_request_sources trs
        ON trs.id = si.transfer_request_source_id
    JOIN transfer_request_items tri
        ON tri.id = trs.transfer_request_item_id
    JOIN transfer_requests tr
        ON tr.id = tri.transfer_request_id
    WHERE si.id = NEW.shipment_item_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    IF v_request.request_type <> 'closure_salvage' THEN
        IF EXISTS (
            SELECT 1
            FROM closure_salvage_cargo_dispositions d
            WHERE d.operation_key = NEW.operation_key
        ) THEN
            RAISE EXCEPTION 'DISPOSITION_REQUEST_TYPE_MISMATCH';
        END IF;

        RETURN NEW;
    END IF;

    SELECT
        d.transfer_request_item_id,
        d.shipment_item_id,
        d.disposition_type,
        d.quantity,
        d.destination_storage_point_id,
        d.reason,
        d.accounting_act_number,
        d.created_by
    INTO v_disposition
    FROM closure_salvage_cargo_dispositions d
    WHERE d.operation_key = NEW.operation_key;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'CLOSURE_SALVAGE_DISPOSITION_REQUIRED';
    END IF;

    IF v_disposition.transfer_request_item_id
       IS DISTINCT FROM v_request.transfer_request_item_id
       OR v_disposition.shipment_item_id
       IS DISTINCT FROM NEW.shipment_item_id THEN
        RAISE EXCEPTION 'DISPOSITION_SHIPMENT_MISMATCH';
    END IF;

    IF v_disposition.disposition_type
       IS DISTINCT FROM NEW.operation_type THEN
        RAISE EXCEPTION 'DISPOSITION_OPERATION_TYPE_MISMATCH';
    END IF;

    IF v_disposition.quantity
       IS DISTINCT FROM NEW.quantity THEN
        RAISE EXCEPTION 'DISPOSITION_QUANTITY_MISMATCH';
    END IF;

    IF v_disposition.destination_storage_point_id
       IS DISTINCT FROM NEW.storage_point_id THEN
        RAISE EXCEPTION 'DISPOSITION_RETURN_POINT_MISMATCH';
    END IF;

    IF v_disposition.reason
       IS DISTINCT FROM NEW.reason_code THEN
        RAISE EXCEPTION 'DISPOSITION_REASON_MISMATCH';
    END IF;

    IF v_disposition.accounting_act_number
       IS DISTINCT FROM NEW.accounting_act_number THEN
        RAISE EXCEPTION 'DISPOSITION_ACCOUNTING_ACT_MISMATCH';
    END IF;

    IF v_disposition.created_by
       IS DISTINCT FROM NEW.performed_by THEN
        RAISE EXCEPTION 'DISPOSITION_ACTOR_MISMATCH';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_validate_closure_salvage_cargo_operation
BEFORE INSERT
ON shipment_cargo_operations
FOR EACH ROW
EXECUTE FUNCTION validate_closure_salvage_cargo_operation();


-- =========================================================
-- 5. ATOMIC DISPOSITION REGISTRATION
-- =========================================================

CREATE OR REPLACE FUNCTION register_closure_salvage_disposition(
    p_transfer_request_item_id UUID,
    p_shipment_item_id UUID,
    p_disposition_type TEXT,
    p_quantity INTEGER,
    p_reason TEXT,
    p_responsible_user_id UUID,
    p_actor_user_id UUID,
    p_operation_key UUID,
    p_return_storage_point_id UUID DEFAULT NULL,
    p_return_disposition TEXT DEFAULT NULL,
    p_accounting_act_number TEXT DEFAULT NULL,
    p_comment TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_existing RECORD;
    v_disposition_id UUID;
    v_operation_id UUID;
    v_request_id UUID;
BEGIN
    IF p_operation_key IS NULL THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_REQUIRED';
    END IF;

    IF p_transfer_request_item_id IS NULL
       OR p_shipment_item_id IS NULL
       OR p_actor_user_id IS NULL
       OR p_responsible_user_id IS NULL THEN
        RAISE EXCEPTION 'REQUIRED_ARGUMENT_MISSING';
    END IF;

    IF p_disposition_type NOT IN ('return', 'loss', 'writeoff') THEN
        RAISE EXCEPTION 'INVALID_DISPOSITION_TYPE';
    END IF;

    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;

    IF NULLIF(BTRIM(p_reason), '') IS NULL
       OR LENGTH(BTRIM(p_reason)) > 100 THEN
        RAISE EXCEPTION 'INVALID_DISPOSITION_REASON';
    END IF;

    IF p_comment IS NOT NULL
       AND LENGTH(p_comment) > 2000 THEN
        RAISE EXCEPTION 'COMMENT_TOO_LONG';
    END IF;

    IF p_disposition_type = 'return' THEN
        IF p_return_storage_point_id IS NULL THEN
            RAISE EXCEPTION 'RETURN_STORAGE_POINT_REQUIRED';
        END IF;

        IF p_return_disposition NOT IN ('available', 'blocked') THEN
            RAISE EXCEPTION 'INVALID_RETURN_DISPOSITION';
        END IF;

        IF p_accounting_act_number IS NOT NULL THEN
            RAISE EXCEPTION 'ACCOUNTING_ACT_NOT_ALLOWED';
        END IF;

    ELSIF p_disposition_type = 'loss' THEN
        IF p_return_storage_point_id IS NOT NULL
           OR p_return_disposition IS NOT NULL
           OR p_accounting_act_number IS NOT NULL THEN
            RAISE EXCEPTION 'INVALID_LOSS_ARGUMENTS';
        END IF;

    ELSIF p_disposition_type = 'writeoff' THEN
        IF p_return_storage_point_id IS NOT NULL
           OR p_return_disposition IS NOT NULL THEN
            RAISE EXCEPTION 'INVALID_WRITEOFF_ARGUMENTS';
        END IF;

        IF NULLIF(BTRIM(p_accounting_act_number), '') IS NULL
           OR LENGTH(BTRIM(p_accounting_act_number)) > 100 THEN
            RAISE EXCEPTION 'INVALID_WRITEOFF_ACCOUNTING_ACT';
        END IF;
    END IF;

    -- Idempotency lock.
    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    -- Discover request ID without acquiring a row lock.
    SELECT tri.transfer_request_id
    INTO v_request_id
    FROM transfer_request_items tri
    JOIN transfer_request_sources trs
        ON trs.transfer_request_item_id = tri.id
    JOIN shipment_items si
        ON si.transfer_request_source_id = trs.id
    WHERE tri.id = p_transfer_request_item_id
      AND si.id = p_shipment_item_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHIPMENT_REQUEST_ITEM_MISMATCH';
    END IF;

    -- Canonical lock order starts with the request.
    PERFORM 1
    FROM transfer_requests
    WHERE id = v_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    PERFORM 1
    FROM transfer_request_items
    WHERE id = p_transfer_request_item_id
    FOR UPDATE;

    -- Shipment execution performs its own source, trip,
    -- shipment and shipment-item locks in the canonical order.
    SELECT *
    INTO v_existing
    FROM closure_salvage_cargo_dispositions
    WHERE operation_key = p_operation_key
    FOR UPDATE;

    IF FOUND THEN
        IF v_existing.transfer_request_item_id
               IS DISTINCT FROM p_transfer_request_item_id
           OR v_existing.shipment_item_id
               IS DISTINCT FROM p_shipment_item_id
           OR v_existing.disposition_type
               IS DISTINCT FROM p_disposition_type
           OR v_existing.quantity
               IS DISTINCT FROM p_quantity
           OR v_existing.reason
               IS DISTINCT FROM BTRIM(p_reason)
           OR v_existing.responsible_user_id
               IS DISTINCT FROM p_responsible_user_id
           OR v_existing.created_by
               IS DISTINCT FROM p_actor_user_id
           OR v_existing.destination_storage_point_id
               IS DISTINCT FROM p_return_storage_point_id
           OR v_existing.return_disposition
               IS DISTINCT FROM p_return_disposition
           OR v_existing.accounting_act_number
               IS DISTINCT FROM p_accounting_act_number
           OR v_existing.comment
               IS DISTINCT FROM p_comment THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        v_disposition_id := v_existing.id;

    ELSE
        INSERT INTO closure_salvage_cargo_dispositions (
            transfer_request_item_id,
            shipment_item_id,
            operation_key,
            disposition_type,
            quantity,
            destination_storage_point_id,
            return_disposition,
            reason,
            accounting_act_number,
            responsible_user_id,
            created_by,
            comment
        )
        VALUES (
            p_transfer_request_item_id,
            p_shipment_item_id,
            p_operation_key,
            p_disposition_type,
            p_quantity,
            p_return_storage_point_id,
            p_return_disposition,
            BTRIM(p_reason),
            p_accounting_act_number,
            p_responsible_user_id,
            p_actor_user_id,
            p_comment
        )
        RETURNING id INTO v_disposition_id;
    END IF;

    v_operation_id := resolve_shipment_cargo(
        p_shipment_item_id,
        p_disposition_type,
        p_quantity,
        p_actor_user_id,
        p_operation_key,
        BTRIM(p_reason),
        p_return_storage_point_id,
        p_return_disposition,
        p_accounting_act_number,
        p_comment
    );

    RETURN v_operation_id;
END;
$$;


-- =========================================================
-- 6. DISPOSITION AND EXECUTION OVERVIEW
-- =========================================================

CREATE OR REPLACE VIEW v_closure_salvage_cargo_dispositions AS
SELECT
    d.id AS disposition_id,

    tr.id AS transfer_request_id,
    tr.request_number,
    tr.status AS request_status,

    tri.id AS transfer_request_item_id,
    tri.product_id,

    d.shipment_item_id,
    s.id AS shipment_id,
    s.shipment_number,

    d.disposition_type,
    d.quantity,

    d.destination_storage_point_id,
    d.return_disposition,

    d.reason,
    d.accounting_act_number,

    d.responsible_user_id,
    d.created_by,
    d.operation_key,
    d.created_at,

    sco.id AS cargo_operation_id,
    sco.operation_type AS executed_operation_type,
    sco.occurred_at AS executed_at

FROM closure_salvage_cargo_dispositions d

JOIN transfer_request_items tri
    ON tri.id = d.transfer_request_item_id

JOIN transfer_requests tr
    ON tr.id = tri.transfer_request_id

JOIN shipment_items si
    ON si.id = d.shipment_item_id

JOIN shipments s
    ON s.id = si.shipment_id

LEFT JOIN shipment_cargo_operations sco
    ON sco.operation_key = d.operation_key;


-- =========================================================
-- 7. DISPOSITION EXECUTION INTEGRITY
-- =========================================================

CREATE OR REPLACE VIEW v_closure_salvage_disposition_integrity AS
SELECT
    d.id AS disposition_id,
    d.operation_key,
    d.transfer_request_item_id,
    d.shipment_item_id,
    d.disposition_type,
    d.quantity,

    sco.id AS cargo_operation_id,

    CASE
        WHEN sco.id IS NULL THEN 'pending_execution'
        WHEN sco.operation_type <> d.disposition_type
            THEN 'operation_type_mismatch'
        WHEN sco.quantity <> d.quantity
            THEN 'quantity_mismatch'
        WHEN sco.reason_code <> d.reason
            THEN 'reason_mismatch'
        WHEN sco.performed_by <> d.created_by
            THEN 'actor_mismatch'
        WHEN sco.accounting_act_number
             IS DISTINCT FROM d.accounting_act_number
            THEN 'accounting_act_mismatch'
        ELSE 'consistent'
    END AS integrity_status

FROM closure_salvage_cargo_dispositions d

LEFT JOIN shipment_cargo_operations sco
    ON sco.operation_key = d.operation_key;


-- =========================================================
-- 8. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regprocedure(
        'public.resolve_shipment_cargo(uuid,text,integer,uuid,uuid,text,uuid,text,text,text)'
    ) IS NULL THEN
        RAISE EXCEPTION 'RESOLVE_SHIPMENT_CARGO_FUNCTION_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.shipment_cargo_operations'
    ) IS NULL THEN
        RAISE EXCEPTION 'SHIPMENT_CARGO_OPERATIONS_TABLE_NOT_FOUND';
    END IF;

    IF to_regclass(
        'public.transfer_request_sources'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCES_TABLE_NOT_FOUND';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_trigger
        WHERE tgname = 'trg_validate_closure_salvage_disposition'
          AND NOT tgisinternal
    ) THEN
        RAISE EXCEPTION 'DISPOSITION_VALIDATION_TRIGGER_NOT_FOUND';
    END IF;
END;
$$;
