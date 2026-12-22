import { apiClient } from "@/shared/api";

import type {
  CurrentUser,
  UpdateProfileInput,
  ChangePasswordInput,
} from "@/shared/types";

export const ProfileApi = {
  getProfile(): Promise<CurrentUser> {
    return apiClient.get<CurrentUser>("/api/profile");
  },

  updateProfile(data: UpdateProfileInput): Promise<CurrentUser> {
    return apiClient.patch<CurrentUser>("/api/profile", data);
  },

  changePassword(data: ChangePasswordInput): Promise<{ success: true }> {
    return apiClient.post<{ success: true }>("/api/profile/password", data);
  },
};
