"use client";

import { ProfileApi } from "@/features/profile/api/profile.api";

import type { ChangePasswordInput } from "@/shared/types";

export function useChangePassword() {
  async function changePassword(data: ChangePasswordInput) {
    return ProfileApi.changePassword(data);
  }

  return {
    changePassword,
  };
}
