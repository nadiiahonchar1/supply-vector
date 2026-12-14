import { NextRequest, NextResponse } from "next/server";

import { handleApiError } from "@/lib/errors";
import { inventoryService } from "@/lib/inventory";

type RouteContext = {
  params: Promise<{
    id: string;
  }>;
};

export async function GET(_request: NextRequest, context: RouteContext) {
  try {
    const { id } = await context.params;

    const inventory = await inventoryService.getOverviewById(id);

    return NextResponse.json(inventory);
  } catch (error) {
    return handleApiError(error);
  }
}
