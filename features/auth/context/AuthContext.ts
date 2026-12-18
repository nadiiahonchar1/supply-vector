"use client";

import { createContext } from "react";
import type { AuthSession } from "@/shared/types";

export type AuthContextValue = {
  user: AuthSession | null;
  setUser: (user: AuthSession | null) => void;
  logout: () => Promise<void>;
  isAuthenticated: boolean;
};

export const AuthContext = createContext<AuthContextValue | null>(null);
