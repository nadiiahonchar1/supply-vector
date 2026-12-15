import { ROLE_HIERARCHY } from "@/shared/constants";
import type { AuthUser, Role } from "@/shared/types";

export function canManageRole(actorRole: Role, targetRole: Role): boolean {
  return ROLE_HIERARCHY[actorRole] > ROLE_HIERARCHY[targetRole];
}

export class RolePolicy {
  static canAssignRole(current: AuthUser, targetRole: Role): boolean {
    return current.roles.some((role) => canManageRole(role, targetRole));
  }

  static canChangeUserRole(
    current: AuthUser,
    currentUserRole: Role,
    targetRole: Role,
  ): boolean {
    return current.roles.some(
      (role) =>
        canManageRole(role, currentUserRole) && canManageRole(role, targetRole),
    );
  }
}
