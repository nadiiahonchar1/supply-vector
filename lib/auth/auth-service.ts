import { UnauthorizedError } from "@/lib/errors";
import type { LoginInput } from "@/shared/types";

import { authRepository } from "./auth.repository";
import { getCurrentUser } from "./get-current-user";
import { passwordRepository } from "./password.repository";
import { verifyPassword } from "./password";
import { createSession, deleteCurrentSession } from "./session";

export async function loginUser(input: LoginInput) {
  const email = input.email.trim().toLowerCase();

  const user = await authRepository.getUserForLogin(email);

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

  await authRepository.updateLastLogin(user.id);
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
