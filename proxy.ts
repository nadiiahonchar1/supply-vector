import { NextRequest, NextResponse } from "next/server";

import { authRepository } from "@/lib/auth/auth.repository";
import { passwordRepository } from "@/lib/auth/password.repository";
import { SESSION_COOKIE } from "@/shared/constants";

const PUBLIC_PATHS = ["/login", "/api/auth", "/_next", "/favicon.ico"];

export async function proxy(req: NextRequest) {
  const token = req.cookies.get(SESSION_COOKIE)?.value;
  const { pathname } = req.nextUrl;

  const isPublic = PUBLIC_PATHS.some(
    (path) => pathname === path || pathname.startsWith(`${path}/`),
  );

  if (isPublic) {
    return NextResponse.next();
  }

  if (!token) {
    return NextResponse.redirect(new URL("/login", req.url));
  }

  const session = await authRepository.getSession(token);

  if (!session) {
    const response = NextResponse.redirect(new URL("/login", req.url));
    response.cookies.delete(SESSION_COOKIE);

    return response;
  }

  const isApiRoute = pathname.startsWith("/api");
  const isProfilePage =
    pathname === "/profile" || pathname.startsWith("/profile/");

  if (!isApiRoute && !isProfilePage) {
    const pendingReset = await passwordRepository.getPendingPasswordReset(
      session.user_id,
    );

    const mustChangePassword = pendingReset !== null;

    if (mustChangePassword) {
      return NextResponse.redirect(new URL("/profile?forceChange=1", req.url));
    }
  }

  return NextResponse.next();
}

export const config = {
  matcher: ["/:path*"],
};
