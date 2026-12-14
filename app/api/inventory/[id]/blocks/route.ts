import { NextRequest, NextResponse } from "next/server";

import { handleApiError } from "@/lib/errors";
import { inventoryService } from "@/lib/inventory";

type RouteContext = {
  params: Promise<{
    id: string;
  }>;
};

export async function GET(request: NextRequest, context: RouteContext) {
  try {
    const { id } = await context.params;
    const searchParams = request.nextUrl.searchParams;

    const blocks = await inventoryService.getBlocks(id, {
      limit:
        searchParams.get("limit") === null
          ? undefined
          : Number(searchParams.get("limit")),
      offset:
        searchParams.get("offset") === null
          ? undefined
          : Number(searchParams.get("offset")),
    });

    return NextResponse.json(blocks);
  } catch (error) {
    return handleApiError(error);
  }
}
