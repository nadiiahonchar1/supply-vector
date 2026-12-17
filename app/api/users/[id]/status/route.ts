import { NextResponse } from "next/server";

import { usersService } from "@/lib/users";
import { handleApiError } from "@/lib/errors";

import type { UpdateUserStatusInput } from "@/shared/types";

type Params = {
  params: Promise<{ id: string }>;
};

export async function PATCH(request: Request, { params }: Params) {
  try {
    const { id } = await params;
    const input = (await request.json()) as UpdateUserStatusInput;

    const user = await usersService.updateUserStatus(id, input);

    return NextResponse.json(user);
  } catch (error) {
    return handleApiError(error);
  }
}
