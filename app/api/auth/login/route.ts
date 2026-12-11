import { NextResponse } from "next/server";
import { loginSchema } from "@/shared/validation";
import { loginUser } from "@/lib/auth/server";
import { AuditService } from "@/lib/audit";
import { handleApiError, ValidationError } from "@/lib/errors";
import { validate } from "@/lib/validation";

export async function POST(request: Request) {
  try {
    let body: unknown;

    try {
      body = await request.json();
    } catch {
      throw new ValidationError("Invalid JSON body");
    }

    const input = validate(loginSchema, body);
    const result = await loginUser(input);

    const forwardedFor = request.headers.get("x-forwarded-for");
    const ipAddress = forwardedFor?.split(",")[0]?.trim() ?? null;

    await AuditService.log({
      userId: result.userId,
      action: "auth:login",
      entityType: "auth",
      entityId: result.userId,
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
