import { ROLE_HIERARCHY } from "@/shared/constants";
import type { Role } from "@/shared/types";
import { canManageRole } from "./role.policy";

export class UserPolicy {
  static canViewUsers(role: Role): boolean {
    return ROLE_HIERARCHY[role] >= ROLE_HIERARCHY.manager;
  }

  static canCreateUser(role: Role): boolean {
    return ROLE_HIERARCHY[role] >= ROLE_HIERARCHY.admin;
  }

  static canDeleteUser(role: Role, targetRole: Role): boolean {
    return canManageRole(role, targetRole);
  }

  static canChangePassword(userId: string, targetUserId: string): boolean {
    return userId === targetUserId;
  }
}
