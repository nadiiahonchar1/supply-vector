import { sql } from "@/db";

import type { ProfileDbRow } from "./profile.types";

type UpdateProfileData = {
  first_name: string;
  last_name: string;
};

export const profileRepository = {
  async updateProfile(
    userId: string,
    data: UpdateProfileData,
  ): Promise<ProfileDbRow | null> {
    const rows = await sql`
      UPDATE users
      SET
        first_name = ${data.first_name},
        last_name = ${data.last_name},
        updated_at = NOW()
      WHERE id = ${userId}::UUID
        AND is_active = TRUE
        AND deleted_at IS NULL
      RETURNING
        id,
        email,
        first_name,
        last_name,
        is_active
    `;

    const row = (rows as unknown as ProfileDbRow[])[0];

    return row ?? null;
  },
};
