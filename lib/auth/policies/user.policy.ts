import { ROLE_HIERARCHY } from "@/shared/constants";
import type { AuthUser, Role } from "@/shared/types";
import { RolePolicy } from "./role.policy";

export class UserPolicy {
  static canViewUsers(current: AuthUser): boolean {
    return current.roles.some(
      (role) => ROLE_HIERARCHY[role] >= ROLE_HIERARCHY.manager,
    );
  }

  static canCreateUser(current: AuthUser): boolean {
    return current.roles.some(
      (role) => ROLE_HIERARCHY[role] >= ROLE_HIERARCHY.admin,
    );
  }

  static canManageUser(current: AuthUser, targetRoles: Role[]): boolean {
    return RolePolicy.canAssignRoles(current, targetRoles);
  }

  static canChangePassword(userId: string, targetUserId: string): boolean {
    return userId === targetUserId;
  }
}
