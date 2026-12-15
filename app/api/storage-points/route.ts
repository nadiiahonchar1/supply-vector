import { NextRequest, NextResponse } from "next/server";

import { handleApiError } from "@/lib/errors";
import { storagePointsService } from "@/lib/storage-points";
import type { StoragePointStatus } from "@/shared/constants";

export async function GET(request: NextRequest) {
  try {
      const searchParams = request.nextUrl.searchParams;
      
      const statusParam = searchParams.get("status");

      const status = statusParam
        ? (statusParam as StoragePointStatus)
        : undefined;

    const storagePoints = await storagePointsService.getAll({
      status,
      city: searchParams.get("city") ?? undefined,
      search: searchParams.get("search") ?? undefined,
      pagination: {
        limit:
          searchParams.get("limit") === null
            ? undefined
            : Number(searchParams.get("limit")),
        offset:
          searchParams.get("offset") === null
            ? undefined
            : Number(searchParams.get("offset")),
      },
    });

    return NextResponse.json(storagePoints);
  } catch (error) {
    return handleApiError(error);
  }
}

export async function POST(request: NextRequest) {
  try {
    const body = await request.json();
    const storagePoint = await storagePointsService.create(body);

    return NextResponse.json(storagePoint, { status: 201 });
  } catch (error) {
    return handleApiError(error);
  }
}
