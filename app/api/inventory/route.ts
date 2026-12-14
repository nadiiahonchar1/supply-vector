import { NextRequest, NextResponse } from "next/server";

import { handleApiError } from "@/lib/errors";
import { inventoryService } from "@/lib/inventory";

export async function GET(request: NextRequest) {
  try {
    const searchParams = request.nextUrl.searchParams;

    const inventory = await inventoryService.getOverview({
      storagePointId: searchParams.get("storage_point_id") ?? undefined,
      productId: searchParams.get("product_id") ?? undefined,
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

    return NextResponse.json(inventory);
  } catch (error) {
    return handleApiError(error);
  }
}
