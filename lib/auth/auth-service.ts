import { UnauthorizedError } from "@/lib/errors";
import { AuditService } from "@/lib/audit";
import { validate } from "@/lib/validation";
import { loginSchema } from "@/shared/validation";

import { authRepository } from "./auth.repository";
import { getCurrentUser } from "./get-current-user";
import { passwordRepository } from "./password.repository";
import { verifyPassword } from "./password";
import { createSession, deleteCurrentSession } from "./session";

type AuthRequestMetadata = {
  ipAddress?: string | null;
  userAgent?: string | null;
};

export async function loginUser(
  rawInput: unknown,
  metadata: AuthRequestMetadata = {},
) {
  const input = validate(loginSchema, rawInput);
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

  await AuditService.log({
    userId: user.id,
    action: "auth:login",
    entityType: "auth",
    entityId: user.id,
    ipAddress: metadata.ipAddress,
    userAgent: metadata.userAgent,
  });

  return {
    userId: user.id,
    email: user.email,
    mustChangePassword: Boolean(pendingReset),
  };
}

export async function logoutUser(
  metadata: AuthRequestMetadata = {},
): Promise<void> {
  const user = await getCurrentUser();

  await deleteCurrentSession();

  if (!user) {
    return;
  }

  await AuditService.log({
    userId: user.id,
    action: "auth:logout",
    entityType: "auth",
    entityId: user.id,
    ipAddress: metadata.ipAddress,
    userAgent: metadata.userAgent,
  });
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
