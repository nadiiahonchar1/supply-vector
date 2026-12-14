import { NextRequest, NextResponse } from "next/server";

import { handleApiError } from "@/lib/errors";
import { inventoryService } from "@/lib/inventory";

type RouteContext = {
  params: Promise<{
    id: string;
  }>;
};

export async function POST(request: NextRequest, context: RouteContext) {
  try {
    const { id } = await context.params;
    const body = await request.json();

    const movementId = await inventoryService.adjustInventory({
      ...body,
      inventoryId: id,
    });

    return NextResponse.json({ movementId }, { status: 201 });
  } catch (error) {
    return handleApiError(error);
  }
}
