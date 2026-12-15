import { NextResponse } from "next/server";
import { handleApiError } from "@/lib/errors";
import { inventoryService } from "@/lib/inventory";

type RouteContext = {
  params: Promise<{
    receiptId: string;
  }>;
};

export async function GET(_request: Request, { params }: RouteContext) {
  try {
    const { receiptId } = await params;
    const receipt = await inventoryService.getReceiptById(receiptId);

    return NextResponse.json(receipt);
  } catch (error) {
    return handleApiError(error);
  }
}
