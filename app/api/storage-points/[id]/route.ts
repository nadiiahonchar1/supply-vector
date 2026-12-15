import { NextRequest, NextResponse } from "next/server";

import { handleApiError } from "@/lib/errors";
import { storagePointsService } from "@/lib/storage-points";

type RouteContext = {
  params: Promise<{
    id: string;
  }>;
};

export async function GET(_request: NextRequest, { params }: RouteContext) {
  try {
    const { id } = await params;
    const storagePoint = await storagePointsService.getById(id);

    return NextResponse.json(storagePoint);
  } catch (error) {
    return handleApiError(error);
  }
}

export async function PATCH(request: NextRequest, { params }: RouteContext) {
  try {
    const { id } = await params;
    const body = await request.json();

    const storagePoint = await storagePointsService.update(id, body);

    return NextResponse.json(storagePoint);
  } catch (error) {
    return handleApiError(error);
  }
}
