import { NextRequest, NextResponse } from "next/server";

import { ValidationError } from "@/lib/errors";
import { handleApiError } from "@/lib/errors";
import { inventoryService } from "@/lib/inventory";

export async function GET(request: NextRequest) {
  try {
    const searchParams = request.nextUrl.searchParams;
    const inventoryId = searchParams.get("inventory_id");

    if (!inventoryId) {
      throw new ValidationError("inventory_id is required");
    }

    const movements = await inventoryService.getMovements(inventoryId, {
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
