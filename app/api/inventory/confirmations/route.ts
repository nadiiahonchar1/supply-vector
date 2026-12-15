import { NextRequest, NextResponse } from "next/server";
import { handleApiError } from "@/lib/errors";
import { inventoryService } from "@/lib/inventory";

export async function POST(request: NextRequest) {
  try {
    const body = await request.json();
    const result = await inventoryService.confirmOperation(body);

    return NextResponse.json(result, { status: 201 });
  } catch (error) {
    return handleApiError(error);
  }
}
