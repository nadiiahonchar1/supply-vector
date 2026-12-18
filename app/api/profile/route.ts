import { NextResponse } from "next/server";

import { handleApiError, ValidationError } from "@/lib/errors";
import { profileService } from "@/lib/profile";

export async function GET() {
  try {
    const profile = await profileService.getProfile();

    return NextResponse.json(profile);
  } catch (error) {
    return handleApiError(error);
  }
}

export async function PATCH(request: Request) {
  try {
    let body: unknown;

    try {
      body = await request.json();
    } catch {
      throw new ValidationError("Invalid JSON body");
    }

    const profile = await profileService.updateProfile(body);

    return NextResponse.json(profile);
  } catch (error) {
    return handleApiError(error);
  }
}
