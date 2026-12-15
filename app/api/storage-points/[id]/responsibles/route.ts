import { NextRequest, NextResponse } from "next/server";
import { handleApiError } from "@/lib/errors";
import { storagePointResponsiblesService } from "@/lib/storage-points";

type RouteContext = {
  params: Promise<{ id: string }>;
};

export async function GET(request: NextRequest, context: RouteContext) {
  try {
    const { id } = await context.params;
    const includeHistory =
      request.nextUrl.searchParams.get("history") === "true";

    const result = await storagePointResponsiblesService.getAll(
      id,
      includeHistory,
    );

    return NextResponse.json(result);
  } catch (error) {
    return handleApiError(error);
  }
}

export async function POST(request: NextRequest, context: RouteContext) {
  try {
    const { id } = await context.params;
    const body: unknown = await request.json();

    const result = await storagePointResponsiblesService.assign(id, body);

    return NextResponse.json(result, { status: 201 });
  } catch (error) {
    return handleApiError(error);
  }
}
