import { NextResponse } from "next/server";

import { ApiError } from "@/lib/errors/api-error";

export function handleApiError(error: unknown) {
  if (error instanceof ApiError) {
    return NextResponse.json(
      {
        message: error.message,
        ...(error.details !== undefined ? { details: error.details } : {}),
      },
      {
        status: error.status,
      },
    );
  }

  console.error("[API_ERROR]", error);

  return NextResponse.json(
    {
      message: "Internal server error",
    },
    {
      status: 500,
    },
  );
}
