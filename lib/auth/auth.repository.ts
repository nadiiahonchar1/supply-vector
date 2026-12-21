
import { sql } from "@/db";

export type LoginUserRow = {
  id: string;
  email: string;
  password_hash: string;
  is_active: boolean;
  deleted_at: string | null;
};

export type SessionRecord = {
  id: string;
  user_id: string;
  expires_at: Date | string;
};

export type CurrentUserRow = {
  id: string;
  email: string;
  first_name: string;
  last_name: string;
  is_active: boolean;
  roles: string[];
  permissions: string[];
};

export const authRepository = {
  async getUserForLogin(email: string): Promise<LoginUserRow | null> {
    const rows = (await sql`
      SELECT
        id,
        email,
        password_hash,
        is_active,
        deleted_at
      FROM users
      WHERE LOWER(email) = ${email}
      LIMIT 1
    `) as LoginUserRow[];

    return rows[0] ?? null;
  },

  async updateLastLogin(userId: string): Promise<void> {
    await sql`
      UPDATE users
      SET last_login_at = NOW()
      WHERE id = ${userId}::UUID
    `;
  },

  async createSession(
    userId: string,
    token: string,
    expiresAt: Date,
  ): Promise<void> {
    await sql`
      INSERT INTO sessions (
        user_id,
        token,
        expires_at
      )
      VALUES (
        ${userId}::UUID,
        ${token},
        ${expiresAt}
      )
    `;
  },

  async getSession(token: string): Promise<SessionRecord | null> {
    const rows = (await sql`
      SELECT
        s.id,
        s.user_id,
        s.expires_at
      FROM sessions s
      INNER JOIN users u
        ON u.id = s.user_id
      WHERE s.token = ${token}
        AND s.expires_at > NOW()
        AND u.is_active = TRUE
        AND u.deleted_at IS NULL
      LIMIT 1
    `) as SessionRecord[];

    const session = rows[0];

    if (!session) {
      return null;
    }

    await sql`
      UPDATE sessions
      SET last_used_at = NOW()
      WHERE id = ${session.id}::UUID
    `;

    return session;
  },

  async getCurrentUser(userId: string): Promise<CurrentUserRow | null> {
    const rows = (await sql`
      SELECT
        u.id,
        u.email,
        u.first_name,
        u.last_name,
        u.is_active,

        COALESCE(
          ARRAY_AGG(DISTINCT r.code)
            FILTER (WHERE r.code IS NOT NULL),
          ARRAY[]::TEXT[]
        ) AS roles,

        COALESCE(
          ARRAY_AGG(DISTINCT p.code)
            FILTER (WHERE p.code IS NOT NULL),
          ARRAY[]::TEXT[]
        ) AS permissions

      FROM users u

      LEFT JOIN user_roles ur
        ON ur.user_id = u.id

      LEFT JOIN roles r
        ON r.id = ur.role_id

      LEFT JOIN role_permissions rp
        ON rp.role_id = r.id

      LEFT JOIN permissions p
        ON p.id = rp.permission_id

      WHERE u.id = ${userId}::UUID
        AND u.is_active = TRUE
        AND u.deleted_at IS NULL

      GROUP BY
        u.id,
        u.email,
        u.first_name,
        u.last_name,
        u.is_active

      LIMIT 1
    `) as CurrentUserRow[];

    return rows[0] ?? null;
  },

  async deleteSession(token: string): Promise<void> {
    await sql`
      DELETE FROM sessions
      WHERE token = ${token}
    `;
  },

  async deleteUserSessions(
    userId: string,
    exceptToken?: string,
  ): Promise<void> {
    if (exceptToken) {
      await sql`
      DELETE FROM sessions
      WHERE user_id = ${userId}::UUID
        AND token <> ${exceptToken}
    `;
      return;
    }

    await sql`
    DELETE FROM sessions
    WHERE user_id = ${userId}::UUID
  `;
  },
};
