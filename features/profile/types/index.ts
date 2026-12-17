import type { Role } from "@/shared/types";
export type Profile = {
  id: string;
  email: string;
  first_name: string;
  last_name: string;
  roles: Role[];
  is_active: boolean;
};

export type ChangePasswordInput = {
  currentPassword: string;
  newPassword: string;
};
