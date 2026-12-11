import { NextResponse } from "next/server";

import { getCurrentUser, logoutUser } from "@/lib/auth/server";
import { AuditService } from "@/lib/audit";
import { handleApiError } from "@/lib/errors";

export async function POST() {
  try {
    const user = await getCurrentUser();

    await logoutUser();

    if (user) {
      await AuditService.log({
        userId: user.id,
        action: "auth:logout",
        entityType: "auth",
        entityId: user.id,
      });
    }

    return NextResponse.json({
      success: true,
    });
  } catch (error) {
    return handleApiError(error);
  }
}
