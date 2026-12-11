import { sql } from "@/db";
import { UnauthorizedError } from "@/lib/errors";
import {
  verifyPassword,
  createSession,
  deleteCurrentSession,
} from "@/lib/auth/server";

import type { LoginInput } from "@/shared/types";

type LoginUserRow = {
  id: string;
  email: string;
  password_hash: string;
  is_active: boolean;
  deleted_at: string | null;
};

export async function hasPendingPasswordReset(
  userId: string,
): Promise<boolean> {
  const rows = (await sql`
    SELECT id
    FROM password_resets
    WHERE user_id = ${userId}
      AND used_at IS NULL
      AND expires_at > NOW()
    LIMIT 1
  `) as { id: string }[];

  return rows.length > 0;
}

export async function loginUser(input: LoginInput) {
  const email = input.email.trim().toLowerCase();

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

  const user = rows[0];

  if (!user || !user.is_active || user.deleted_at !== null) {
    throw new UnauthorizedError("Invalid email or password");
  }

  const passwordIsValid = await verifyPassword(
    input.password,
    user.password_hash,
  );

  if (!passwordIsValid) {
    throw new UnauthorizedError("Invalid email or password");
  }

  await sql`
    UPDATE users
    SET last_login_at = NOW()
    WHERE id = ${user.id}
  `;

  await createSession(user.id);

  const mustChangePassword = await hasPendingPasswordReset(user.id);

  return {
    userId: user.id,
    email: user.email,
    mustChangePassword,
  };
}

export async function logoutUser(): Promise<void> {
  await deleteCurrentSession();
}