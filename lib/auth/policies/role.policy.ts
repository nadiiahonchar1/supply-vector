import { ROLE_HIERARCHY } from "@/shared/constants";
import type { AuthUser, Role } from "@/shared/types";

export function canManageRole(actorRole: Role, targetRole: Role): boolean {
  return ROLE_HIERARCHY[actorRole] > ROLE_HIERARCHY[targetRole];
}

function canManageRoles(actorRoles: Role[], targetRoles: Role[]): boolean {
  if (targetRoles.length === 0) {
    return false;
  }

  return actorRoles.some((actorRole) =>
    targetRoles.every((targetRole) => canManageRole(actorRole, targetRole)),
  );
}

export class RolePolicy {
  static canAssignRoles(current: AuthUser, targetRoles: Role[]): boolean {
    return canManageRoles(current.roles, targetRoles);
  }

  static canChangeUserRoles(
    current: AuthUser,
    currentRoles: Role[],
    targetRoles: Role[],
  ): boolean {
    return (
      canManageRoles(current.roles, currentRoles) &&
      canManageRoles(current.roles, targetRoles)
    );
  }
}
