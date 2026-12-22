"use client";

import { useMutation } from "@tanstack/react-query";

import { profileApi } from "@/features/profile/api/profile.api";

export function useUpdateProfile() {
  const mutation = useMutation({
    mutationFn: profileApi.updateProfile,
  });

  return {
    updateProfile: mutation.mutateAsync,
  };
}
