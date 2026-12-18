import { NextResponse } from "next/server";

import { handleApiError } from "@/lib/errors";
import { passwordService } from "@/lib/auth/password.service";

type Params = {
  params: Promise<{ id: string }>;
};

export async function POST(_request: Request, { params }: Params) {
  try {
    const { id } = await params;

    const result = await passwordService.resetUserPassword(id);

    return NextResponse.json(result);
  } catch (error) {
    return handleApiError(error);
  }
}
