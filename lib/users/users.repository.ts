import { sql } from "@/db";

import { TEMPORARY_PASSWORD_LIFETIME_DAYS } from "@/shared/constants";

import type { Role, User } from "@/shared/types";

type Pagination = {
  limit: number;
  offset: number;
};

type UserDbRow = {
  id: string;
  email: string;
  first_name: string;
  last_name: string;
  is_active: boolean;
  roles: Role[];
};

type UserCountDbRow = {
  total: number;
};

type RoleIdDbRow = {
  id: string;
  code: Role;
};

function mapUserRow(row: UserDbRow): User {
  return {
    id: row.id,
    email: row.email,
    first_name: row.first_name,
    last_name: row.last_name,
    is_active: row.is_active,
    roles: row.roles,
  };
}

export const usersRepository = {
  async getUsers(
    actorHierarchyLevel: number,
    pagination: Pagination,
  ): Promise<{ users: User[]; total: number }> {
    const countRows = await sql`
      SELECT COUNT(*)::INT AS total
      FROM users u
      WHERE u.deleted_at IS NULL
        AND EXISTS (
          SELECT 1
          FROM user_roles ur
          WHERE ur.user_id = u.id
        )
        AND NOT EXISTS (
          SELECT 1
          FROM user_roles ur
          INNER JOIN roles r
            ON r.id = ur.role_id
          WHERE ur.user_id = u.id
            AND r.hierarchy_level >= ${actorHierarchyLevel}
        )
    `;

    const total = (countRows as unknown as UserCountDbRow[])[0]?.total ?? 0;

    const userRows = await sql`
      SELECT
        u.id,
        u.email,
        u.first_name,
        u.last_name,
        u.is_active,
        ARRAY_AGG(
          r.code
          ORDER BY r.hierarchy_level DESC, r.code
        ) AS roles
      FROM users u
      INNER JOIN user_roles ur
        ON ur.user_id = u.id
      INNER JOIN roles r
        ON r.id = ur.role_id
      WHERE u.deleted_at IS NULL
        AND NOT EXISTS (
          SELECT 1
          FROM user_roles target_ur
          INNER JOIN roles target_role
            ON target_role.id = target_ur.role_id
          WHERE target_ur.user_id = u.id
            AND target_role.hierarchy_level >= ${actorHierarchyLevel}
        )
      GROUP BY
        u.id,
        u.email,
        u.first_name,
        u.last_name,
        u.is_active
      ORDER BY
        MAX(r.hierarchy_level) DESC,
        u.last_name,
        u.first_name,
        u.id
      LIMIT ${pagination.limit}
      OFFSET ${pagination.offset}
    `;

    const users = (userRows as unknown as UserDbRow[]).map(mapUserRow);

    return { users, total };
  },

  async getUserById(userId: string): Promise<User | null> {
    const rows = await sql`
      SELECT
        u.id,
        u.email,
        u.first_name,
        u.last_name,
        u.is_active,
        ARRAY_AGG(
          r.code
          ORDER BY r.hierarchy_level DESC, r.code
        ) AS roles
      FROM users u
      INNER JOIN user_roles ur
        ON ur.user_id = u.id
      INNER JOIN roles r
        ON r.id = ur.role_id
      WHERE u.id = ${userId}::UUID
        AND u.deleted_at IS NULL
      GROUP BY
        u.id,
        u.email,
        u.first_name,
        u.last_name,
        u.is_active
      LIMIT 1
    `;

    const row = (rows as unknown as UserDbRow[])[0];

    return row ? mapUserRow(row) : null;
  },

  async emailExists(email: string): Promise<boolean> {
    const rows = await sql`
      SELECT 1
      FROM users
      WHERE LOWER(email) = LOWER(${email})
        AND deleted_at IS NULL
      LIMIT 1
    `;

    return rows.length > 0;
  },

  async getRoleIds(roles: Role[]): Promise<Map<Role, string>> {
    const rows = await sql`
      SELECT id, code
      FROM roles
      WHERE code IN (
        SELECT jsonb_array_elements_text(
          ${JSON.stringify(roles)}::JSONB
        )
      )
    `;

    const roleRows = rows as unknown as RoleIdDbRow[];

    return new Map(roleRows.map((row) => [row.code, row.id]));
  },

  async createUser(input: {
    id: string;
    email: string;
    first_name: string;
    last_name: string;
    passwordHash: string;
    creatorId: string;
    roleIds: string[];
    passwordResetToken: string;
  }): Promise<void> {
    await sql.transaction([
      sql`
        INSERT INTO users (
          id,
          email,
          first_name,
          last_name,
          password_hash,
          is_active,
          created_by
        )
        VALUES (
          ${input.id}::UUID,
          ${input.email},
          ${input.first_name},
          ${input.last_name},
          ${input.passwordHash},
          TRUE,
          ${input.creatorId}::UUID
        )
      `,
      sql`
        INSERT INTO user_roles (
            user_id,
            role_id,
            assigned_by
        )
        SELECT
            ${input.id}::UUID,
            role_id.value::UUID,
            ${input.creatorId}::UUID
        FROM jsonb_array_elements_text(
            ${JSON.stringify(input.roleIds)}::JSONB
        ) AS role_id(value)
        `,
      sql`
        INSERT INTO password_history (
          user_id,
          password_hash
        )
        VALUES (
          ${input.id}::UUID,
          ${input.passwordHash}
        )
      `,
      sql`
        INSERT INTO password_resets (
          user_id,
          token,
          expires_at
        )
        VALUES (
          ${input.id}::UUID,
          ${input.passwordResetToken},
          NOW() + (${TEMPORARY_PASSWORD_LIFETIME_DAYS} * INTERVAL '1 day')
        )
      `,
    ]);
  },

  async updateUserRoles(
    userId: string,
    roleIds: string[],
    assignedBy: string,
  ): Promise<void> {
    await sql.transaction([
      sql`
      DELETE FROM user_roles
      WHERE user_id = ${userId}::UUID
    `,
      sql`
      INSERT INTO user_roles (
        user_id,
        role_id,
        assigned_by
      )
      SELECT
        ${userId}::UUID,
        role_id.value::UUID,
        ${assignedBy}::UUID
      FROM jsonb_array_elements_text(
        ${JSON.stringify(roleIds)}::JSONB
      ) AS role_id(value)
    `,
    ]);
  },

  async updateUserStatus(userId: string, isActive: boolean): Promise<boolean> {
    const rows = await sql`
    WITH updated_user AS (
      UPDATE users
      SET
        is_active = ${isActive},
        updated_at = NOW()
      WHERE id = ${userId}::UUID
        AND deleted_at IS NULL
      RETURNING id
    ),
    deleted_sessions AS (
      DELETE FROM sessions
      WHERE user_id IN (
        SELECT id
        FROM updated_user
      )
        AND ${!isActive}
      RETURNING id
    )
    SELECT id
    FROM updated_user
  `;

    return rows.length > 0;
  },
};
