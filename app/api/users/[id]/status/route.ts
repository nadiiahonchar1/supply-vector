import { NextResponse } from "next/server";

import { handleApiError, ValidationError } from "@/lib/errors";
import { usersService } from "@/lib/users";

type Params = {
  params: Promise<{ id: string }>;
};

export async function PATCH(request: Request, { params }: Params) {
  try {
    const { id } = await params;

    let body: unknown;

    try {
      body = await request.json();
    } catch {
      throw new ValidationError("Invalid JSON body");
    }

    const user = await usersService.updateUserStatus(id, body);

    return NextResponse.json(user);
  } catch (error) {
    return handleApiError(error);
  }
}
