"use client";

import { useMutation } from "@tanstack/react-query";

import { profileApi } from "@/features/profile/api/profile.api";

export function useChangePassword() {
  const mutation = useMutation({
    mutationFn: profileApi.changePassword,
  });

  return {
    changePassword: mutation.mutateAsync,
  };
}
