"use client";

import { useCallback, useMemo, useState } from "react";
import { useRouter } from "next/navigation";
import toast from "react-hot-toast";

import { logout } from "../api/auth.api";
import { AuthContext } from "./AuthContext";
import { ApiClientError } from "@/shared/api";
import { AUTH_TEXT } from "../constants/auth-text";
import type { AuthSession } from "@/shared/types";

type AuthProviderProps = {
  children: React.ReactNode;
  initialUser: AuthSession | null;
};

export function AuthProvider({ children, initialUser }: AuthProviderProps) {
  return (
    <AuthProviderState
      key={initialUser ? JSON.stringify(initialUser) : "anonymous"}
      initialUser={initialUser}
    >
      {children}
    </AuthProviderState>
  );
}

function AuthProviderState({ children, initialUser }: AuthProviderProps) {
  const router = useRouter();

  const [user, setUser] = useState<AuthSession | null>(initialUser);

  const handleLogout = useCallback(async () => {
    try {
      await logout();
    } catch (error) {
      if (error instanceof ApiClientError && error.status === 0) {
        toast.error(AUTH_TEXT.error.network);
        return;
      }

      throw error;
    }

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
