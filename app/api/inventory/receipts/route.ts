import { NextRequest, NextResponse } from "next/server";
import { handleApiError, ValidationError } from "@/lib/errors";
import { inventoryService } from "@/lib/inventory";

export async function GET(request: NextRequest) {
  try {
    const searchParams = request.nextUrl.searchParams;
    const storagePointId = searchParams.get("storage_point_id");

    if (!storagePointId) {
      throw new ValidationError("Storage point ID is required");
    }

    const receipts = await inventoryService.getReceipts(storagePointId, {
      limit:
        searchParams.get("limit") === null
          ? undefined
          : Number(searchParams.get("limit")),
      offset:
        searchParams.get("offset") === null
          ? undefined
          : Number(searchParams.get("offset")),
    });

    return NextResponse.json(receipts);
  } catch (error) {
    return handleApiError(error);
  }
}

export async function POST(request: NextRequest) {
  try {
    const body = await request.json();
    const result = await inventoryService.registerReceipt(body);

    return NextResponse.json(result, { status: 201 });
  } catch (error) {
    return handleApiError(error);
  }
}
