import { UnauthorizedError } from "@/lib/errors";

import type { LoginInput } from "@/shared/types";
import { getCurrentUser } from "./get-current-user";
import { verifyPassword } from "./password";
import { passwordRepository } from "./password.repository";
import { createSession, deleteCurrentSession } from "./session";

import { sql } from "@/db";

type LoginUserRow = {
  id: string;
  email: string;
  password_hash: string;
  is_active: boolean;
  deleted_at: string | null;
};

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

  const pendingReset = await passwordRepository.getPendingPasswordReset(
    user.id,
  );

  if (pendingReset?.is_expired) {
    throw new UnauthorizedError(
      "Temporary password has expired. Contact an administrator.",
    );
  }

  await sql`
    UPDATE users
    SET last_login_at = NOW()
    WHERE id = ${user.id}
  `;

  await createSession(user.id);

  return {
    userId: user.id,
    email: user.email,
    mustChangePassword: Boolean(pendingReset),
  };
}

export async function logoutUser(): Promise<void> {
  await deleteCurrentSession();
}

export async function getAuthSession() {
  const user = await getCurrentUser();

  if (!user) {
    return null;
  }

  const pendingReset = await passwordRepository.getPendingPasswordReset(
    user.id,
  );

  return {
    ...user,
    mustChangePassword: Boolean(pendingReset),
    passwordResetExpired: pendingReset?.is_expired ?? false,
  };
}

export async function hasPendingPasswordReset(
  userId: string,
): Promise<boolean> {
  const pendingReset = await passwordRepository.getPendingPasswordReset(userId);

  return pendingReset !== null;
}