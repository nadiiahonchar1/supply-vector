"use client";

import { useCallback, useMemo, useState } from "react";
import { useRouter } from "next/navigation";
import { logout } from "../api/auth.api";
import { AuthContext } from "./AuthContext";
import type { AuthSession } from "@/shared/types";

type AuthProviderProps = {
  children: React.ReactNode;
  initialUser: AuthSession | null;
};

export function AuthProvider({ children, initialUser }: AuthProviderProps) {
  const router = useRouter();
  const [user, setUser] = useState<AuthSession | null>(initialUser);

  const handleLogout = useCallback(async () => {
    await logout();

    setUser(null);
    router.replace("/login");
    router.refresh();
  }, [router]);

  const value = useMemo(
    () => ({
      user,
      setUser,
      logout: handleLogout,
      isAuthenticated: user !== null,
    }),
    [user, handleLogout],
  );

  return <AuthContext.Provider value={value}>{children}</AuthContext.Provider>;
}
