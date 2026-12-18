import { NextResponse } from "next/server";

import { getAuthSession } from "@/lib/auth/server";
import { handleApiError, UnauthorizedError } from "@/lib/errors";

export async function GET() {
  try {
    const session = await getAuthSession();

    if (!session) {
      throw new UnauthorizedError();
    }

    return NextResponse.json(session);
  } catch (error) {
    return handleApiError(error);
  }
}
