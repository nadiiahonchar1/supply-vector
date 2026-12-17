import { NextResponse } from "next/server";

import { passwordService } from "@/lib/auth/password.service";
import { handleApiError, ValidationError } from "@/lib/errors";

export async function POST(request: Request) {
  try {
    let body: unknown;

    try {
      body = await request.json();
    } catch {
      throw new ValidationError("Invalid JSON body");
    }

    await passwordService.changePassword(
      body as {
        currentPassword: string;
        newPassword: string;
      },
    );

    return NextResponse.json({
      success: true,
    });
  } catch (error) {
    return handleApiError(error);
  }
}
