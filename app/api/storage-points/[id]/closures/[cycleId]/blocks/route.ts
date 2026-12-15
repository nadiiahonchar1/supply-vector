import { NextResponse } from "next/server";
import { handleApiError } from "@/lib/errors";
import { storagePointClosuresService } from "@/lib/storage-points";

type RouteContext = {
  params: Promise<{
    id: string;
    cycleId: string;
  }>;
};

export async function GET(_request: Request, context: RouteContext) {
  try {
    const { id, cycleId } = await context.params;

    const result = await storagePointClosuresService.getBlocks(id, cycleId);

    return NextResponse.json(result);
  } catch (error) {
    return handleApiError(error);
  }
}
