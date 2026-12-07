-- =========================================================
-- 1. SOURCE ALLOCATION CHANGE HISTORY
-- =========================================================

CREATE TABLE transfer_request_source_allocation_history (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    transfer_request_source_id UUID NOT NULL
        REFERENCES transfer_request_sources(id)
        ON DELETE RESTRICT,

    old_quantity INTEGER NOT NULL
        CHECK (old_quantity > 0),

    new_quantity INTEGER NOT NULL
        CHECK (new_quantity > 0),

    reason TEXT NOT NULL
        CHECK (
            LENGTH(BTRIM(reason)) BETWEEN 1 AND 2000
        ),

    operation_key UUID NOT NULL UNIQUE,

    changed_by UUID NOT NULL
        REFERENCES users(id)
        ON DELETE RESTRICT,

    changed_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT chk_source_allocation_history_values_differ
        CHECK (old_quantity <> new_quantity)
);


CREATE INDEX idx_source_allocation_history_source
    ON transfer_request_source_allocation_history (
        transfer_request_source_id,
        changed_at DESC
    );


-- =========================================================
-- 2. IMMUTABLE SOURCE ALLOCATION HISTORY
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_source_allocation_history_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'SOURCE_ALLOCATION_HISTORY_IMMUTABLE';
END;
$$;


CREATE TRIGGER trg_source_allocation_history_immutable
BEFORE UPDATE OR DELETE
ON transfer_request_source_allocation_history
FOR EACH ROW
EXECUTE FUNCTION prevent_source_allocation_history_mutation();


-- =========================================================
-- 3. SOURCE CANCELLATION TOTAL
-- =========================================================

CREATE OR REPLACE FUNCTION get_source_cancelled_quantity(
    p_source_id UUID
)
RETURNS BIGINT
LANGUAGE sql
STABLE
AS $$
    SELECT COALESCE(SUM(cs.quantity), 0)::BIGINT
    FROM transfer_request_item_cancellation_sources cs
    WHERE cs.transfer_request_source_id = p_source_id;
$$;


-- =========================================================
-- 4. VALIDATE TOTAL SOURCE ALLOCATION
-- =========================================================

CREATE OR REPLACE FUNCTION validate_transfer_request_source_allocation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_request_id UUID;
    v_item_id UUID;

    v_requested_quantity BIGINT;
    v_cancelled_quantity BIGINT;
    v_effective_allocated BIGINT;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'SOURCE_DELETION_NOT_ALLOWED';
    END IF;

    IF TG_OP = 'UPDATE' THEN
        IF NEW.transfer_request_item_id
           IS DISTINCT FROM OLD.transfer_request_item_id
           OR NEW.transfer_request_id
           IS DISTINCT FROM OLD.transfer_request_id THEN
            RAISE EXCEPTION 'SOURCE_ITEM_REASSIGNMENT_NOT_ALLOWED';
        END IF;
    END IF;

    v_request_id := NEW.transfer_request_id;
    v_item_id := NEW.transfer_request_item_id;

    -- Canonical order: request -> item.
    PERFORM 1
    FROM transfer_requests
    WHERE id = v_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    SELECT
        requested_quantity,
        cancelled_quantity
    INTO
        v_requested_quantity,
        v_cancelled_quantity
    FROM transfer_request_items
    WHERE id = v_item_id
      AND transfer_request_id = v_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;

    SELECT COALESCE(
        SUM(trs.allocated_quantity::BIGINT)
        - SUM(
            get_source_cancelled_quantity(trs.id)
        ),
        0
    )
    INTO v_effective_allocated
    FROM transfer_request_sources trs
    WHERE trs.transfer_request_item_id = v_item_id
      AND (
          TG_OP <> 'UPDATE'
          OR trs.id <> NEW.id
      );

    v_effective_allocated :=
        v_effective_allocated
        + NEW.allocated_quantity
        - get_source_cancelled_quantity(
            CASE
                WHEN TG_OP = 'UPDATE' THEN NEW.id
                ELSE NULL
            END
        );

    IF v_effective_allocated < 0 THEN
        RAISE EXCEPTION 'INVALID_SOURCE_ALLOCATION_BALANCE';
    END IF;

    IF v_effective_allocated >
       v_requested_quantity - v_cancelled_quantity THEN
        RAISE EXCEPTION 'SOURCE_ALLOCATION_EXCEEDS_REMAINING_REQUEST';
    END IF;

    RETURN NEW;
END;
$$;


CREATE TRIGGER trg_transfer_request_source_allocation_guard
BEFORE INSERT OR UPDATE
ON transfer_request_sources
FOR EACH ROW
EXECUTE FUNCTION validate_transfer_request_source_allocation();


-- =========================================================
-- 5. VALIDATE SOURCE ALLOCATION AGAINST LOGISTICS
-- =========================================================

CREATE OR REPLACE FUNCTION validate_source_allocation_logistics(
    p_source_id UUID,
    p_new_quantity INTEGER
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_active_reserved BIGINT := 0;

    v_loaded_quantity BIGINT := 0;
    v_unloaded_quantity BIGINT := 0;
    v_resolved_quantity BIGINT := 0;

    v_committed_quantity BIGINT := 0;
    v_cancelled_quantity BIGINT := 0;
    v_effective_allocation BIGINT := 0;
BEGIN
    IF p_source_id IS NULL
       OR p_new_quantity IS NULL
       OR p_new_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_SOURCE_ALLOCATION_ARGUMENT';
    END IF;

    SELECT get_source_cancelled_quantity(p_source_id)
    INTO v_cancelled_quantity;

    v_effective_allocation :=
        p_new_quantity::BIGINT - v_cancelled_quantity;

    IF v_effective_allocation < 0 THEN
        RAISE EXCEPTION 'SOURCE_ALLOCATION_BELOW_CANCELLED_QUANTITY';
    END IF;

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
    WHERE ir.transfer_request_source_id = p_source_id;

    IF v_active_reserved < 0 THEN
        RAISE EXCEPTION 'INVALID_SOURCE_RESERVATION_BALANCE';
    END IF;

    SELECT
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
        v_loaded_quantity,
        v_unloaded_quantity,
        v_resolved_quantity
    FROM shipment_items si
    JOIN shipment_cargo_operations sco
        ON sco.shipment_item_id = si.id
    WHERE si.transfer_request_source_id = p_source_id;

    v_committed_quantity :=
        v_loaded_quantity
        - v_unloaded_quantity
        - v_resolved_quantity;

    IF v_committed_quantity < 0 THEN
        RAISE EXCEPTION 'INVALID_SOURCE_CARGO_BALANCE';
    END IF;

    -- Active reservations and unresolved cargo are distinct
    -- commitments and must both fit into the allocation.
    IF v_active_reserved + v_committed_quantity >
       v_effective_allocation THEN
        RAISE EXCEPTION 'SOURCE_ALLOCATION_BELOW_LOGISTIC_COMMITMENT';
    END IF;
END;
$$;


-- =========================================================
-- 6. CHANGE SOURCE ALLOCATION
-- =========================================================

CREATE OR REPLACE FUNCTION change_transfer_request_source_allocation(
    p_source_id UUID,
    p_new_quantity INTEGER,
    p_user_id UUID,
    p_operation_key UUID,
    p_reason TEXT
)
RETURNS UUID
LANGUAGE plpgsql
AS $$
DECLARE
    v_request_id UUID;
    v_item_id UUID;

    v_request RECORD;
    v_item RECORD;
    v_source RECORD;
    v_existing RECORD;

    v_total_other BIGINT := 0;
    v_cancelled_quantity BIGINT := 0;
    v_effective_total BIGINT := 0;

    v_history_id UUID;
BEGIN
    -- -----------------------------------------------------
    -- 6.1. Validate arguments
    -- -----------------------------------------------------

    IF p_source_id IS NULL
       OR p_user_id IS NULL
       OR p_operation_key IS NULL THEN
        RAISE EXCEPTION 'REQUIRED_ARGUMENT_MISSING';
    END IF;

    IF p_new_quantity IS NULL OR p_new_quantity <= 0 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;

    IF NULLIF(BTRIM(p_reason), '') IS NULL
       OR LENGTH(BTRIM(p_reason)) > 2000 THEN
        RAISE EXCEPTION 'CHANGE_REASON_REQUIRED';
    END IF;


    -- -----------------------------------------------------
    -- 6.2. Idempotency
    -- -----------------------------------------------------

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_operation_key::TEXT, 0)
    );

    SELECT *
    INTO v_existing
    FROM transfer_request_source_allocation_history
    WHERE operation_key = p_operation_key;

    IF FOUND THEN
        IF v_existing.transfer_request_source_id
                IS DISTINCT FROM p_source_id
           OR v_existing.new_quantity
                IS DISTINCT FROM p_new_quantity
           OR v_existing.changed_by
                IS DISTINCT FROM p_user_id
           OR v_existing.reason
                IS DISTINCT FROM BTRIM(p_reason) THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN v_existing.id;
    END IF;


    -- -----------------------------------------------------
    -- 6.3. Discover parent identifiers without row locks
    -- -----------------------------------------------------

    SELECT
        transfer_request_id,
        transfer_request_item_id
    INTO
        v_request_id,
        v_item_id
    FROM transfer_request_sources
    WHERE id = p_source_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;


    -- -----------------------------------------------------
    -- 6.4. Canonical lock order:
    --      request -> item -> source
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
    WHERE id = v_item_id
      AND transfer_request_id = v_request.id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_ITEM_NOT_FOUND';
    END IF;

    SELECT *
    INTO v_source
    FROM transfer_request_sources
    WHERE id = p_source_id
      AND transfer_request_id = v_request.id
      AND transfer_request_item_id = v_item.id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_SOURCE_NOT_FOUND';
    END IF;

    IF v_request.status NOT IN (
        'draft',
        'approved',
        'in_progress'
    ) THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_EDITABLE';
    END IF;

    IF p_new_quantity = v_source.allocated_quantity THEN
        RAISE EXCEPTION 'QUANTITY_UNCHANGED';
    END IF;


    -- -----------------------------------------------------
    -- 6.5. Calculate effective allocation of other sources
    -- -----------------------------------------------------

    SELECT COALESCE(
        SUM(
            trs.allocated_quantity::BIGINT
            - get_source_cancelled_quantity(trs.id)
        ),
        0
    )
    INTO v_total_other
    FROM transfer_request_sources trs
    WHERE trs.transfer_request_item_id = v_item.id
      AND trs.id <> p_source_id;

    v_cancelled_quantity :=
        get_source_cancelled_quantity(p_source_id);

    v_effective_total :=
        v_total_other
        + p_new_quantity::BIGINT
        - v_cancelled_quantity;

    IF v_effective_total < 0 THEN
        RAISE EXCEPTION 'INVALID_SOURCE_ALLOCATION_BALANCE';
    END IF;

    IF v_effective_total >
       v_item.requested_quantity::BIGINT
       - v_item.cancelled_quantity::BIGINT THEN
        RAISE EXCEPTION 'SOURCE_ALLOCATION_EXCEEDS_REMAINING_REQUEST';
    END IF;


    -- -----------------------------------------------------
    -- 6.6. Validate remaining logistics commitments
    -- -----------------------------------------------------

    PERFORM validate_source_allocation_logistics(
        p_source_id,
        p_new_quantity
    );


    -- -----------------------------------------------------
    -- 6.7. Update allocation
    -- -----------------------------------------------------

    UPDATE transfer_request_sources
    SET
        allocated_quantity = p_new_quantity,
        updated_at = NOW()
    WHERE id = p_source_id;


    -- -----------------------------------------------------
    -- 6.8. Record immutable history
    -- -----------------------------------------------------

    INSERT INTO transfer_request_source_allocation_history (
        transfer_request_source_id,
        old_quantity,
        new_quantity,
        reason,
        operation_key,
        changed_by
    )
    VALUES (
        p_source_id,
        v_source.allocated_quantity,
        p_new_quantity,
        BTRIM(p_reason),
        p_operation_key,
        p_user_id
    )
    RETURNING id
    INTO v_history_id;

    RETURN v_history_id;
END;
$$;


-- =========================================================
-- 7. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regclass(
        'public.transfer_request_item_cancellation_sources'
    ) IS NULL THEN
        RAISE EXCEPTION
            'CANCELLATION_SOURCE_HISTORY_TABLE_MISSING';
    END IF;

    IF to_regclass(
        'public.transfer_request_source_allocation_history'
    ) IS NULL THEN
        RAISE EXCEPTION
            'SOURCE_ALLOCATION_HISTORY_TABLE_MISSING';
    END IF;

    IF to_regprocedure(
        'public.change_transfer_request_source_allocation(uuid,integer,uuid,uuid,text)'
    ) IS NULL THEN
        RAISE EXCEPTION
            'SOURCE_ALLOCATION_FUNCTION_MISSING';
    END IF;
END;
$$;
