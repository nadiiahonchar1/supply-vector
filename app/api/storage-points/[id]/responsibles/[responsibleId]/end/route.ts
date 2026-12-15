import { NextRequest, NextResponse } from "next/server";
import { handleApiError } from "@/lib/errors";
import { storagePointResponsiblesService } from "@/lib/storage-points";

type RouteContext = {
  params: Promise<{ responsibleId: string }>;
};

export async function PATCH(request: NextRequest, context: RouteContext) {
  try {
    const { responsibleId } = await context.params;
    const body = (await request.json()) as { validUntil?: string };

    const result = await storagePointResponsiblesService.end(
      responsibleId,
      body.validUntil,
    );

    return NextResponse.json(result);
  } catch (error) {
    return handleApiError(error);
  }
}
