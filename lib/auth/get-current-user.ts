import { cache } from "react";
import { sql } from "@/db";
import { getSessionFromCookie } from "@/lib/auth/session";
import { ROLES } from "@/shared/constants/roles";

import type { CurrentUser, Role } from "@/shared/types/auth";

const VALID_ROLES = new Set<string>(Object.values(ROLES));

type CurrentUserRow = {
  id: string;
  email: string;
  first_name: string;
  last_name: string;
  is_active: boolean;
  roles: string[];
  permissions: string[];
};

export const getCurrentUser = cache(async (): Promise<CurrentUser | null> => {
  const session = await getSessionFromCookie();

  if (!session) {
    return null;
  }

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
          ARRAY[]::text[]
        ) AS roles,

        COALESCE(
          ARRAY_AGG(DISTINCT p.code)
            FILTER (WHERE p.code IS NOT NULL),
          ARRAY[]::text[]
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

      WHERE u.id = ${session.user_id}
        AND u.is_active = true
        AND u.deleted_at IS NULL

      GROUP BY
        u.id,
        u.email,
        u.first_name,
        u.last_name,
        u.is_active

      LIMIT 1
    `) as CurrentUserRow[];

  const row = rows[0];

  if (!row) {
    return null;
  }

  const roles = row.roles.filter((role): role is Role => VALID_ROLES.has(role));

  return {
    id: row.id,
    email: row.email,
    first_name: row.first_name,
    last_name: row.last_name,
    is_active: row.is_active,
    roles,
    permissions: row.permissions,
  };
});