"use client";

import { useAuth } from "../../context/useAuth";

export function useLogout() {
  const { logout } = useAuth();

  return { logout };
}
