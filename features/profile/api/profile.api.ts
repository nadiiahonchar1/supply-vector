import { apiClient } from "@/shared/api";

import type {
  UpdateProfileInput,
  ChangePasswordInput,
  CurrentUser,
} from "@/shared/types";

export const profileApi = {
  updateProfile(data: UpdateProfileInput): Promise<CurrentUser> {
    return apiClient.patch<CurrentUser>("/api/profile", data);
  },

  changePassword(data: ChangePasswordInput): Promise<{ success: true }> {
    return apiClient.post<{ success: true }>("/api/profile/password", data);
  },
};
