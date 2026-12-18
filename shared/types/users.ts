import type { Role } from "@/shared/types/auth";

export type User = {
  id: string;
  email: string;
  first_name: string;
  last_name: string;
  is_active: boolean;
  roles: Role[];
};

export type CreateUserInput = {
  email: string;
  first_name: string;
  last_name: string;
  roles: Role[];
};

export type CreateUserResponse = {
  user: User;
  temporaryPassword: string;
};

export type ChangeUserRolesInput = {
  roles: Role[];
};

export type UpdateUserStatusInput = {
  is_active: boolean;
};

export type UsersQuery = {
  page?: number;
  limit?: number;
};

export type PaginatedUsersResponse = {
  users: User[];
  total: number;
  page: number;
  totalPages: number;
};
export type ResetUserPasswordResponse = {
  temporaryPassword: string;
};