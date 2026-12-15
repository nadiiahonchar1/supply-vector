import { NextResponse } from "next/server";
import { handleApiError } from "@/lib/errors";
import { storagePointClosuresService } from "@/lib/storage-points";

type RouteContext = {
  params: Promise<{
    id: string;
    blockId: string;
  }>;
};

export async function GET(_request: Request, context: RouteContext) {
  try {
    const { id, blockId } = await context.params;

    const result = await storagePointClosuresService.getInspections(
      id,
      blockId,
    );

    return NextResponse.json(result);
  } catch (error) {
    return handleApiError(error);
  }
}
