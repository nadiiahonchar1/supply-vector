import { sql } from "@/db";
import { cookies } from "next/headers";
import { SESSION_LIFETIME_DAYS, SESSION_COOKIE } from "@/shared/constants";

export type SessionRecord = {
  id: string;
  user_id: string;
  expires_at: Date | string;
};

export async function createSession(userId: string): Promise<void> {
  const token = crypto.randomUUID();

  const expiresAt = new Date();
  expiresAt.setDate(expiresAt.getDate() + SESSION_LIFETIME_DAYS);

  await sql`
    INSERT INTO sessions (
      user_id,
      token,
      expires_at
    )
    VALUES (
      ${userId},
      ${token},
      ${expiresAt}
    )
  `;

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
): Promise<SessionRecord | null> {
  if (!token) {
    return null;
  }

  const sessions = (await sql`
    SELECT
      s.id,
      s.user_id,
      s.expires_at
    FROM sessions s
    INNER JOIN users u
      ON u.id = s.user_id
    WHERE s.token = ${token}
      AND s.expires_at > NOW()
      AND u.is_active = true
      AND u.deleted_at IS NULL
    LIMIT 1
  `) as SessionRecord[];

  const session = sessions[0];

  if (!session) {
    return null;
  }

  await sql`
    UPDATE sessions
    SET last_used_at = NOW()
    WHERE id = ${session.id}
  `;

  return session;
}

export async function getSessionFromCookie(): Promise<SessionRecord | null> {
  const cookieStore = await cookies();
  const token = cookieStore.get(SESSION_COOKIE)?.value;

  return getSession(token);
}

export async function deleteSession(token?: string): Promise<void> {
  if (token) {
    await sql`
      DELETE FROM sessions
      WHERE token = ${token}
    `;
  }

  const cookieStore = await cookies();
  cookieStore.delete(SESSION_COOKIE);
}

export async function deleteCurrentSession(): Promise<void> {
  const cookieStore = await cookies();
  const token = cookieStore.get(SESSION_COOKIE)?.value;

  await deleteSession(token);
}