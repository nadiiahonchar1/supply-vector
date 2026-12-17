import { NextRequest, NextResponse } from "next/server";

import { usersService } from "@/lib/users";
import { handleApiError } from "@/lib/errors";

import type { CreateUserInput } from "@/shared/types";

export async function GET(request: NextRequest) {
  try {
    const searchParams = request.nextUrl.searchParams;

    const result = await usersService.getUsers({
      page: Number(searchParams.get("page") ?? 1),
      limit: Number(searchParams.get("limit") ?? 20),
    });

    return NextResponse.json(result);
  } catch (error) {
    return handleApiError(error);
  }
}

export async function POST(request: Request) {
  try {
    const input = (await request.json()) as CreateUserInput;

    const result = await usersService.createUser(input);

    return NextResponse.json(result, { status: 201 });
  } catch (error) {
    return handleApiError(error);
  }
}
