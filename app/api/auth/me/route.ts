import { NextResponse } from "next/server";

import { getAuthSession } from "@/lib/auth/server";
import { handleApiError } from "@/lib/errors";

export async function GET() {
  try {
    const session = await getAuthSession();

    return NextResponse.json(session);
  } catch (error) {
    return handleApiError(error);
  }
}
