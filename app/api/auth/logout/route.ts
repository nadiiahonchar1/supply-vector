import { NextResponse } from "next/server";

import { logoutUser } from "@/lib/auth/server";
import { handleApiError } from "@/lib/errors";

export async function POST(request: Request) {
  try {
    const forwardedFor = request.headers.get("x-forwarded-for");
    const ipAddress = forwardedFor?.split(",")[0]?.trim() ?? null;

    await logoutUser({
      ipAddress,
      userAgent: request.headers.get("user-agent"),
    });

    return NextResponse.json({
      success: true,
    });
  } catch (error) {
    return handleApiError(error);
  }
}
