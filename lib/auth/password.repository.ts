import { sql } from "@/db";

import { TEMPORARY_PASSWORD_LIFETIME_DAYS } from "@/shared/constants";

export type PasswordResetRecord = {
  id: string;
  is_expired: boolean;
};

type PasswordHashRow = {
  password_hash: string;
};

type PasswordHistoryRow = {
  password_hash: string;
};

type UpdatedPasswordRow = {
  user_id: string;
};

export const passwordRepository = {
  async getCurrentPasswordHash(userId: string): Promise<string | null> {
    const rows = (await sql`
      SELECT password_hash
      FROM users
      WHERE id = ${userId}::UUID
        AND is_active = TRUE
        AND deleted_at IS NULL
      LIMIT 1
    `) as PasswordHashRow[];

    return rows[0]?.password_hash ?? null;
  },

  async getPasswordHistory(userId: string): Promise<string[]> {
    const rows = (await sql`
      SELECT password_hash
      FROM password_history
      WHERE user_id = ${userId}::UUID
      ORDER BY created_at DESC
    `) as PasswordHistoryRow[];

    return rows.map((row) => row.password_hash);
  },

  async getPendingPasswordReset(
    userId: string,
  ): Promise<PasswordResetRecord | null> {
    const rows = (await sql`
      SELECT
        id,
        expires_at <= NOW() AS is_expired
      FROM password_resets
      WHERE user_id = ${userId}::UUID
        AND used_at IS NULL
      LIMIT 1
    `) as PasswordResetRecord[];

    return rows[0] ?? null;
  },

  async updatePassword(input: {
    userId: string;
    passwordHash: string;
    passwordResetId: string | null;
    currentSessionToken: string | null;
  }): Promise<boolean> {
    const rows = (await sql`
    WITH consumed_reset AS (
      UPDATE password_resets
      SET used_at = NOW()
      WHERE id = ${input.passwordResetId}::UUID
        AND user_id = ${input.userId}::UUID
        AND used_at IS NULL
        AND expires_at > NOW()
      RETURNING user_id
    ),
    updated_user AS (
      UPDATE users
      SET
        password_hash = ${input.passwordHash},
        updated_at = NOW()
      WHERE id = ${input.userId}::UUID
        AND is_active = TRUE
        AND deleted_at IS NULL
        AND (
          ${input.passwordResetId}::UUID IS NULL
          OR EXISTS (
            SELECT 1
            FROM consumed_reset
            WHERE user_id = ${input.userId}::UUID
          )
        )
      RETURNING id
    ),
    inserted_history AS (
      INSERT INTO password_history (
        user_id,
        password_hash
      )
      SELECT
        id,
        ${input.passwordHash}
      FROM updated_user
      RETURNING user_id
    ),
    deleted_sessions AS (
      DELETE FROM sessions
      WHERE user_id IN (
        SELECT id FROM updated_user
      )
        AND token IS DISTINCT FROM ${input.currentSessionToken}
      RETURNING id
    )
    SELECT id AS user_id
    FROM updated_user
  `) as UpdatedPasswordRow[];

    return rows.length > 0;
  },

  async resetUserPassword(input: {
    userId: string;
    passwordHash: string;
    resetToken: string;
  }): Promise<boolean> {
    const rows = (await sql`
    WITH updated_user AS (
      UPDATE users
      SET
        password_hash = ${input.passwordHash},
        updated_at = NOW()
      WHERE id = ${input.userId}::UUID
        AND is_active = TRUE
        AND deleted_at IS NULL
      RETURNING id
    ),
    consumed_resets AS (
      UPDATE password_resets
      SET used_at = NOW()
      WHERE user_id IN (
        SELECT id FROM updated_user
      )
        AND used_at IS NULL
      RETURNING id
    ),
    inserted_history AS (
      INSERT INTO password_history (
        user_id,
        password_hash
      )
      SELECT
        id,
        ${input.passwordHash}
      FROM updated_user
      RETURNING user_id
    ),
    inserted_reset AS (
      INSERT INTO password_resets (
        user_id,
        token,
        expires_at
      )
      SELECT
        id,
        ${input.resetToken},
        NOW() + (${TEMPORARY_PASSWORD_LIFETIME_DAYS} * INTERVAL '1 day')
      FROM updated_user
      RETURNING user_id
    ),
    deleted_sessions AS (
      DELETE FROM sessions
      WHERE user_id IN (
        SELECT id FROM updated_user
      )
      RETURNING id
    )
    SELECT id
    FROM updated_user
  `) as { id: string }[];

    return rows.length > 0;
  },
};
