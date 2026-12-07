-- =========================================================
-- 1. TRANSFER REQUEST STATUS HISTORY
-- =========================================================

CREATE TABLE transfer_request_status_history (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    transfer_request_id UUID NOT NULL
        REFERENCES transfer_requests(id)
        ON DELETE RESTRICT,

    old_status TEXT,

    new_status TEXT NOT NULL,

    reason TEXT,

    changed_by UUID
        REFERENCES users(id)
        ON DELETE RESTRICT,

    changed_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT chk_transfer_request_status_history_new_status
        CHECK (
            new_status IN (
                'draft',
                'pending',
                'approved',
                'in_progress',
                'fulfilled',
                'partially_fulfilled',
                'cancelled'
            )
        ),

    CONSTRAINT chk_transfer_request_status_history_old_status
        CHECK (
            old_status IS NULL
            OR old_status IN (
                'draft',
                'pending',
                'approved',
                'in_progress',
                'fulfilled',
                'partially_fulfilled',
                'cancelled'
            )
        ),

    CONSTRAINT chk_transfer_request_status_history_reason
        CHECK (
            reason IS NULL
            OR LENGTH(BTRIM(reason)) BETWEEN 1 AND 2000
        )
);


CREATE INDEX idx_transfer_request_status_history_request
    ON transfer_request_status_history (
        transfer_request_id,
        changed_at DESC
    );


-- =========================================================
-- 2. IMMUTABLE STATUS HISTORY
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_transfer_request_status_history_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'TRANSFER_REQUEST_STATUS_HISTORY_IMMUTABLE';
END;
$$;


CREATE TRIGGER trg_transfer_request_status_history_immutable
BEFORE UPDATE OR DELETE
ON transfer_request_status_history
FOR EACH ROW
EXECUTE FUNCTION prevent_transfer_request_status_history_mutation();


-- =========================================================
-- 3. STATUS CHANGE CONTEXT
-- =========================================================

CREATE OR REPLACE FUNCTION set_transfer_request_status_context(
    p_user_id UUID,
    p_reason TEXT,
    p_operation TEXT
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
BEGIN
    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'STATUS_CHANGE_ACTOR_REQUIRED';
    END IF;

    IF NULLIF(BTRIM(p_reason), '') IS NULL
       OR LENGTH(BTRIM(p_reason)) > 2000 THEN
        RAISE EXCEPTION 'STATUS_CHANGE_REASON_REQUIRED';
    END IF;

    IF p_operation NOT IN (
        'normal',
        'cancel',
        'system'
    ) THEN
        RAISE EXCEPTION 'INVALID_STATUS_CHANGE_OPERATION';
    END IF;

    PERFORM set_config(
        'app.transfer_request_status_user_id',
        p_user_id::TEXT,
        TRUE
    );

    PERFORM set_config(
        'app.transfer_request_status_reason',
        BTRIM(p_reason),
        TRUE
    );

    PERFORM set_config(
        'app.transfer_request_status_operation',
        p_operation,
        TRUE
    );
END;
$$;


-- =========================================================
-- 4. VALIDATE STATUS TRANSITIONS
-- =========================================================

CREATE OR REPLACE FUNCTION validate_transfer_request_status_transition()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_operation TEXT;
BEGIN
    IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
        RETURN NEW;
    END IF;

    v_operation := current_setting(
        'app.transfer_request_status_operation',
        TRUE
    );

    -- Cancellation must go through a controlled cancellation
    -- workflow, which will release reservations and record
    -- cancelled quantities in later migrations.
    IF NEW.status = 'cancelled'
       AND v_operation IS DISTINCT FROM 'cancel'
       AND v_operation IS DISTINCT FROM 'system' THEN
        RAISE EXCEPTION 'CONTROLLED_REQUEST_CANCELLATION_REQUIRED';
    END IF;

    IF OLD.status IN (
        'fulfilled',
        'partially_fulfilled',
        'cancelled'
    ) THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_TERMINAL_STATUS';
    END IF;

    IF OLD.status = 'draft'
       AND NEW.status NOT IN (
           'pending',
           'cancelled'
       ) THEN
        RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_STATUS_TRANSITION';
    END IF;

    IF OLD.status = 'pending'
       AND NEW.status NOT IN (
           'approved',
           'draft',
           'cancelled'
       ) THEN
        RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_STATUS_TRANSITION';
    END IF;

    IF OLD.status = 'approved'
       AND NEW.status NOT IN (
           'in_progress',
           'fulfilled',
           'partially_fulfilled',
           'cancelled'
       ) THEN
        RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_STATUS_TRANSITION';
    END IF;

    IF OLD.status = 'in_progress'
       AND NEW.status NOT IN (
           'approved',
           'fulfilled',
           'partially_fulfilled',
           'cancelled'
       ) THEN
        RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_STATUS_TRANSITION';
    END IF;

    RETURN NEW;
END;
$$;


CREATE TRIGGER trg_transfer_request_status_transition_guard
BEFORE UPDATE OF status
ON transfer_requests
FOR EACH ROW
EXECUTE FUNCTION validate_transfer_request_status_transition();


-- =========================================================
-- 5. RECORD STATUS CHANGES WITH ACTOR AND REASON
-- =========================================================

CREATE OR REPLACE FUNCTION record_transfer_request_status_change()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_user_id UUID;
    v_reason TEXT;
BEGIN
    IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
        RETURN NEW;
    END IF;

    v_user_id := NULLIF(
        current_setting(
            'app.transfer_request_status_user_id',
            TRUE
        ),
        ''
    )::UUID;

    v_reason := NULLIF(
        current_setting(
            'app.transfer_request_status_reason',
            TRUE
        ),
        ''
    );

    INSERT INTO transfer_request_status_history (
        transfer_request_id,
        old_status,
        new_status,
        reason,
        changed_by
    )
    VALUES (
        NEW.id,
        OLD.status,
        NEW.status,
        v_reason,
        v_user_id
    );

    RETURN NEW;
END;
$$;


CREATE TRIGGER trg_transfer_request_status_history_insert
AFTER UPDATE OF status
ON transfer_requests
FOR EACH ROW
EXECUTE FUNCTION record_transfer_request_status_change();


-- =========================================================
-- 6. CONTROLLED STATUS CHANGE
-- =========================================================

CREATE OR REPLACE FUNCTION change_transfer_request_status(
    p_request_id UUID,
    p_new_status TEXT,
    p_user_id UUID,
    p_reason TEXT
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_request RECORD;
BEGIN
    IF p_request_id IS NULL
       OR p_user_id IS NULL
       OR p_new_status IS NULL THEN
        RAISE EXCEPTION 'REQUIRED_ARGUMENT_MISSING';
    END IF;

    IF NULLIF(BTRIM(p_reason), '') IS NULL
       OR LENGTH(BTRIM(p_reason)) > 2000 THEN
        RAISE EXCEPTION 'STATUS_CHANGE_REASON_REQUIRED';
    END IF;

    IF p_new_status NOT IN (
        'draft',
        'pending',
        'approved',
        'in_progress',
        'fulfilled',
        'partially_fulfilled',
        'cancelled'
    ) THEN
        RAISE EXCEPTION 'INVALID_TRANSFER_REQUEST_STATUS';
    END IF;

    SELECT *
    INTO v_request
    FROM transfer_requests
    WHERE id = p_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_NOT_FOUND';
    END IF;

    IF p_new_status = 'cancelled' THEN
        RAISE EXCEPTION 'CONTROLLED_REQUEST_CANCELLATION_FUNCTION_REQUIRED';
    END IF;

    PERFORM set_transfer_request_status_context(
        p_user_id,
        p_reason,
        'normal'
    );

    UPDATE transfer_requests
    SET
        status = p_new_status,
        updated_at = NOW()
    WHERE id = p_request_id;

    -- Clear transaction-local context after the operation.
    PERFORM set_config(
        'app.transfer_request_status_user_id',
        '',
        TRUE
    );

    PERFORM set_config(
        'app.transfer_request_status_reason',
        '',
        TRUE
    );

    PERFORM set_config(
        'app.transfer_request_status_operation',
        '',
        TRUE
    );
END;
$$;


-- =========================================================
-- 7. PREVENT TRANSFER REQUEST DELETION
-- =========================================================

CREATE OR REPLACE FUNCTION prevent_transfer_request_deletion()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'TRANSFER_REQUEST_DELETION_NOT_ALLOWED';
END;
$$;


CREATE TRIGGER trg_transfer_request_delete_guard
BEFORE DELETE
ON transfer_requests
FOR EACH ROW
EXECUTE FUNCTION prevent_transfer_request_deletion();


-- =========================================================
-- 8. PROTECT SUBMITTED REQUEST FIELDS
-- =========================================================

CREATE OR REPLACE FUNCTION protect_submitted_transfer_request()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF OLD.status <> 'draft' THEN
        IF NEW.destination_storage_point_id
           IS DISTINCT FROM OLD.destination_storage_point_id THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_DESTINATION_IMMUTABLE';
        END IF;

        IF NEW.created_by IS DISTINCT FROM OLD.created_by THEN
            RAISE EXCEPTION 'TRANSFER_REQUEST_CREATOR_IMMUTABLE';
        END IF;
    END IF;

    RETURN NEW;
END;
$$;


CREATE TRIGGER trg_transfer_request_submitted_fields_guard
BEFORE UPDATE OF
    destination_storage_point_id,
    created_by
ON transfer_requests
FOR EACH ROW
EXECUTE FUNCTION protect_submitted_transfer_request();


-- =========================================================
-- 9. VERIFY REQUIRED OBJECTS
-- =========================================================

DO $$
BEGIN
    IF to_regclass(
        'public.transfer_request_status_history'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_STATUS_HISTORY_MISSING';
    END IF;

    IF to_regprocedure(
        'public.change_transfer_request_status(uuid,text,uuid,text)'
    ) IS NULL THEN
        RAISE EXCEPTION 'TRANSFER_REQUEST_STATUS_FUNCTION_MISSING';
    END IF;
END;
$$;
