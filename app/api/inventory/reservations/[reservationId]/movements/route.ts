import { NextRequest, NextResponse } from "next/server";
import { handleApiError } from "@/lib/errors";
import { inventoryService } from "@/lib/inventory";

type RouteContext = {
  params: Promise<{
    reservationId: string;
  }>;
};

export async function GET(request: NextRequest, { params }: RouteContext) {
  try {
    const { reservationId } = await params;
    const searchParams = request.nextUrl.searchParams;

    const movements = await inventoryService.getReservationMovements(
      reservationId,
      {
        limit:
          searchParams.get("limit") === null
            ? undefined
            : Number(searchParams.get("limit")),
        offset:
          searchParams.get("offset") === null
            ? undefined
            : Number(searchParams.get("offset")),
      },
    );

    return NextResponse.json(movements);
  } catch (error) {
    return handleApiError(error);
  }
}
