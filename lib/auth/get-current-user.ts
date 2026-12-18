import { cache } from "react";

import { getSessionFromCookie } from "@/lib/auth/session";
import { ROLES } from "@/shared/constants/roles";
import type { CurrentUser, Role } from "@/shared/types/auth";

import { authRepository } from "./auth.repository";

const VALID_ROLES = new Set<string>(Object.values(ROLES));

export const getCurrentUser = cache(async (): Promise<CurrentUser | null> => {
  const session = await getSessionFromCookie();

  if (!session) {
    return null;
  }

  const user = await authRepository.getCurrentUser(session.user_id);

  if (!user) {
    return null;
  }

  const roles = user.roles.filter((role): role is Role =>
    VALID_ROLES.has(role),
  );

  return {
    id: user.id,
    email: user.email,
    first_name: user.first_name,
    last_name: user.last_name,
    is_active: user.is_active,
    roles,
    permissions: user.permissions,
  };
});
