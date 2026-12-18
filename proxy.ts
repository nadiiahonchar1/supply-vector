import { NextRequest, NextResponse } from "next/server";

import { authRepository } from "@/lib/auth/auth.repository";
import { passwordRepository } from "@/lib/auth/password.repository";

const PUBLIC_PATHS = ["/login", "/api/auth", "/_next", "/favicon.ico"];

export async function proxy(req: NextRequest) {
  const token = req.cookies.get("session")?.value;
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

  const session = token ? await authRepository.getSession(token) : null;

  if (!session) {
    const res = NextResponse.redirect(new URL("/login", req.url));
    res.cookies.delete("session");
    return res;
  }

  const isApiRoute = pathname.startsWith("/api");
  const isChangePasswordPage =
    pathname === "/change-password" || pathname.startsWith("/change-password/");

  if (!isApiRoute && !isChangePasswordPage) {
    const pendingReset = await passwordRepository.getPendingPasswordReset(
      session.user_id,
    );

    const mustChangePassword = pendingReset !== null;

    if (mustChangePassword) {
      return NextResponse.redirect(new URL("/change-password", req.url));
    }
  }

  return NextResponse.next();
}

export const config = {
  matcher: ["/:path*"],
};
