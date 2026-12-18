import { AuditService } from "@/lib/audit";
import { requireUser } from "@/lib/auth/permissions";
import { NotFoundError } from "@/lib/errors";
import { validate } from "@/lib/validation";

import type { CurrentUser } from "@/shared/types";
import { updateProfileSchema } from "@/shared/validation";

import { profileRepository } from "./profile.repository";

export const profileService = {
  async getProfile(): Promise<CurrentUser> {
    return requireUser();
  },

  async updateProfile(rawInput: unknown): Promise<CurrentUser> {
    const currentUser = await requireUser();
    const input = validate(updateProfileSchema, rawInput);

    const hasChanges =
      currentUser.first_name !== input.first_name ||
      currentUser.last_name !== input.last_name;

    if (!hasChanges) {
      return currentUser;
    }

    const updatedProfile = await profileRepository.updateProfile(
      currentUser.id,
      input,
    );

    if (!updatedProfile) {
      throw new NotFoundError("User profile not found");
    }

    await AuditService.log({
      userId: currentUser.id,
      action: "user:update",
      entityType: "user",
      entityId: currentUser.id,
      oldValues: {
        first_name: currentUser.first_name,
        last_name: currentUser.last_name,
      },
      newValues: {
        first_name: updatedProfile.first_name,
        last_name: updatedProfile.last_name,
      },
    });

    return {
      ...updatedProfile,
      roles: currentUser.roles,
      permissions: currentUser.permissions,
    };
  },
};
