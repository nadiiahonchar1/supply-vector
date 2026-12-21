import { cookies } from "next/headers";
import { randomUUID } from "crypto";

import { SESSION_COOKIE, SESSION_LIFETIME_DAYS } from "@/shared/constants";
import { authRepository } from "./auth.repository";

export type { SessionRecord } from "./auth.repository";

export async function createSession(userId: string): Promise<void> {
  const token = randomUUID();

  const expiresAt = new Date();
  expiresAt.setDate(expiresAt.getDate() + SESSION_LIFETIME_DAYS);

  await authRepository.createSession(userId, token, expiresAt);

  const cookieStore = await cookies();

  cookieStore.set(SESSION_COOKIE, token, {
    httpOnly: true,
    sameSite: "lax",
    secure: process.env.NODE_ENV === "production",
    path: "/",
    expires: expiresAt,
  });
}

export async function getSession(
  token: string | undefined,
): Promise<import("./auth.repository").SessionRecord | null> {
  if (!token) {
    return null;
  }

  return authRepository.getSession(token);
}

export async function getSessionFromCookie() {
  const cookieStore = await cookies();
  const token = cookieStore.get(SESSION_COOKIE)?.value;

  return getSession(token);
}

export async function deleteSession(token?: string): Promise<void> {
  if (token) {
    await authRepository.deleteSession(token);
  }

  const cookieStore = await cookies();
  cookieStore.delete(SESSION_COOKIE);
}

export async function deleteCurrentSession(): Promise<void> {
  const cookieStore = await cookies();
  const token = cookieStore.get(SESSION_COOKIE)?.value;

  await deleteSession(token);
}

export async function revokeUserSessions(
  userId: string,
  preserveCurrentSession = false,
): Promise<void> {
  const cookieStore = await cookies();
  const currentToken = cookieStore.get(SESSION_COOKIE)?.value;

  await authRepository.deleteUserSessions(
    userId,
    preserveCurrentSession ? currentToken : undefined,
  );
}