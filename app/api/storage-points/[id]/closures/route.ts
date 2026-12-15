import { NextResponse } from "next/server";
import { handleApiError } from "@/lib/errors";
import { storagePointClosuresService } from "@/lib/storage-points";

type RouteContext = {
  params: Promise<{ id: string }>;
};

export async function GET(_request: Request, context: RouteContext) {
  try {
    const { id } = await context.params;
    const result = await storagePointClosuresService.getCycles(id);

    return NextResponse.json(result);
  } catch (error) {
    return handleApiError(error);
  }
}
