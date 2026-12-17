import { ROLE_HIERARCHY } from "@/shared/constants";
import type { CurrentUser, PermissionCode, Role } from "@/shared/types";

import { ForbiddenError, UnauthorizedError } from "@/lib/errors";
import { getCurrentUser } from "@/lib/auth/get-current-user";

export function hasRole(user: CurrentUser, role: Role): boolean {
  return user.roles.includes(role);
}

export function hasMinRole(user: CurrentUser, minRole: Role): boolean {
  const requiredLevel = ROLE_HIERARCHY[minRole];

  return user.roles.some((role) => ROLE_HIERARCHY[role] >= requiredLevel);
}

export function hasPermission(
  user: CurrentUser,
  permission: PermissionCode,
): boolean {
  return user.permissions.includes(permission);
}

export async function requireUser(options?: {
  allowPasswordChange?: boolean;
}): Promise<CurrentUser> {
  const user = await getCurrentUser();

  if (!user) {
    throw new UnauthorizedError();
  }

  if (!options?.allowPasswordChange) {
    const { passwordRepository } =
      await import("@/lib/auth/password.repository");

    const pendingReset = await passwordRepository.getPendingPasswordReset(
      user.id,
    );

    if (pendingReset) {
      throw new ForbiddenError(
        pendingReset.is_expired
          ? "Temporary password has expired. Contact an administrator."
          : "You must change your password before continuing.",
      );
    }
  }

  return user;
}

export async function requireRole(role: Role): Promise<CurrentUser> {
  const user = await requireUser();

  if (!hasRole(user, role)) {
    throw new ForbiddenError();
  }

  return user;
}

export async function requireMinRole(minRole: Role): Promise<CurrentUser> {
  const user = await requireUser();

  if (!hasMinRole(user, minRole)) {
    throw new ForbiddenError();
  }

  return user;
}

export async function requirePermission(
  permission: PermissionCode,
): Promise<CurrentUser> {
  const user = await requireUser();

  if (!hasPermission(user, permission)) {
    throw new ForbiddenError();
  }

  return user;
}