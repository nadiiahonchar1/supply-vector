import type { ROLES } from "@/shared/constants/roles";

export type Role = (typeof ROLES)[keyof typeof ROLES];

export type PermissionCode = string;

export type Permission = PermissionCode;

export type AuthUser = {
  id: string;
  roles: Role[];
  permissions: PermissionCode[];
};

export type CurrentUser = {
  id: string;
  email: string;
  first_name: string;
  last_name: string;
  is_active: boolean;
  roles: Role[];
  permissions: PermissionCode[];
};

export type LoginInput = {
  email: string;
  password: string;
};

export type LoginResponse = {
  email: string;
  mustChangePassword: boolean;
};

export type ChangePasswordInput = {
  currentPassword: string;
  newPassword: string;
};

export type AuthSession = CurrentUser & {
  mustChangePassword: boolean;
  passwordResetExpired: boolean;
};