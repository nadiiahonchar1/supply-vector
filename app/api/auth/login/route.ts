import { NextResponse } from "next/server";

import { loginUser } from "@/lib/auth/server";
import { handleApiError, ValidationError } from "@/lib/errors";

export async function POST(request: Request) {
  try {
    let body: unknown;

    try {
      body = await request.json();
    } catch {
      throw new ValidationError("Invalid JSON body");
    }

    const forwardedFor = request.headers.get("x-forwarded-for");
    const ipAddress = forwardedFor?.split(",")[0]?.trim() ?? null;

    const result = await loginUser(body, {
      ipAddress,
      userAgent: request.headers.get("user-agent"),
    });

    return NextResponse.json({
      email: result.email,
      mustChangePassword: result.mustChangePassword,
    });
  } catch (error) {
    return handleApiError(error);
  }
}
