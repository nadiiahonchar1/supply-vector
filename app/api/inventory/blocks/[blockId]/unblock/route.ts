import { NextRequest, NextResponse } from "next/server";

import { handleApiError } from "@/lib/errors";
import { inventoryService } from "@/lib/inventory";

type RouteContext = {
  params: Promise<{
    blockId: string;
  }>;
};

export async function POST(request: NextRequest, context: RouteContext) {
  try {
    const { blockId } = await context.params;
    const body = await request.json();

    const movementId = await inventoryService.unblockInventory({
      ...body,
      blockId,
    });

    return NextResponse.json({ movementId }, { status: 201 });
  } catch (error) {
    return handleApiError(error);
  }
}
