"use client";

import { ProfileApi } from "@/features/profile/api/profile.api";

import type { CurrentUser, UpdateProfileInput } from "@/shared/types";

export function useUpdateProfile() {
  async function updateProfile(data: UpdateProfileInput): Promise<CurrentUser> {
    return ProfileApi.updateProfile(data);
  }

  return {
    updateProfile,
  };
}
