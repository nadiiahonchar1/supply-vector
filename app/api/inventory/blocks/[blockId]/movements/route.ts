import { NextRequest, NextResponse } from "next/server";

import { handleApiError } from "@/lib/errors";
import { inventoryService } from "@/lib/inventory";

type RouteContext = {
  params: Promise<{
    blockId: string;
  }>;
};

export async function GET(request: NextRequest, context: RouteContext) {
  try {
    const { blockId } = await context.params;
    const searchParams = request.nextUrl.searchParams;

    const movements = await inventoryService.getBlockMovements(blockId, {
      limit:
        searchParams.get("limit") === null
          ? undefined
          : Number(searchParams.get("limit")),
      offset:
        searchParams.get("offset") === null
          ? undefined
          : Number(searchParams.get("offset")),
    });

    return NextResponse.json(movements);
  } catch (error) {
    return handleApiError(error);
  }
}
