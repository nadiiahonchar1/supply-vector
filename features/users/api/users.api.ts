import { apiClient } from "@/shared/api";

import type {
  ChangeUserRolesInput,
  CreateUserInput,
  CreateUserResponse,
  PaginatedUsersResponse,
  UpdateUserStatusInput,
  User,
} from "@/shared/types";

export const usersApi = {
  getUsers(page = 1, limit = 20): Promise<PaginatedUsersResponse> {
    return apiClient.get<PaginatedUsersResponse>(
      `/api/users?page=${page}&limit=${limit}`,
    );
  },

  createUser(data: CreateUserInput): Promise<CreateUserResponse> {
    return apiClient.post<CreateUserResponse>("/api/users", data);
  },

  changeUserRoles(userId: string, data: ChangeUserRolesInput): Promise<User> {
    return apiClient.patch<User>(`/api/users/${userId}/role`, data);
  },

  updateStatus(userId: string, data: UpdateUserStatusInput): Promise<User> {
    return apiClient.patch<User>(`/api/users/${userId}/status`, data);
  },
};
