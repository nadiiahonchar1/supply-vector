import { NextRequest, NextResponse } from "next/server";

import { authRepository } from "@/lib/auth/auth.repository";
import { passwordRepository } from "@/lib/auth/password.repository";
import { SESSION_COOKIE } from "@/shared/constants";

const PUBLIC_PATHS = [
  "/login",
  "/connection-error",
  "/api/auth",
  "/_next",
  "/favicon.ico",
];

function isPublicPath(pathname: string): boolean {
  return PUBLIC_PATHS.some(
    (path) => pathname === path || pathname.startsWith(`${path}/`),
  );
}

function isProfilePage(pathname: string): boolean {
  return pathname === "/profile" || pathname.startsWith("/profile/");
}

function isApiRoute(pathname: string): boolean {
  return pathname.startsWith("/api/");
}

function createConnectionErrorResponse(req: NextRequest): NextResponse {
  if (isApiRoute(req.nextUrl.pathname)) {
    return NextResponse.json(
      {
        error: {
          code: "SERVICE_UNAVAILABLE",
          message:
            "Сервіс тимчасово недоступний. Перевірте підключення до мережі та спробуйте ще раз.",
        },
      },
      { status: 503 },
    );
  }

  return NextResponse.redirect(new URL("/connection-error", req.url));
}

export async function proxy(req: NextRequest) {
  const { pathname } = req.nextUrl;

  if (isPublicPath(pathname)) {
    return NextResponse.next();
  }

  const token = req.cookies.get(SESSION_COOKIE)?.value;

  if (!token) {
    return NextResponse.redirect(new URL("/login", req.url));
  }

  try {
    const session = await authRepository.getSession(token);

    if (!session) {
      const response = NextResponse.redirect(new URL("/login", req.url));

      response.cookies.delete(SESSION_COOKIE);

      return response;
    }

    if (!isApiRoute(pathname) && !isProfilePage(pathname)) {
      const pendingReset = await passwordRepository.getPendingPasswordReset(
        session.user_id,
      );

      if (pendingReset !== null) {
        return NextResponse.redirect(
          new URL("/profile?forceChange=1", req.url),
        );
      }
    }

    return NextResponse.next();
  } catch (error) {
    console.error("[Proxy] Authentication check failed:", error);

    return createConnectionErrorResponse(req);
  }
}

export const config = {
  matcher: ["/:path*"],
};
