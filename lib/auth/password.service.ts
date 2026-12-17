
import { AuditService } from "@/lib/audit/audit.service";
import { requireUser } from "@/lib/auth/permissions";
import { verifyPassword, hashPassword } from "@/lib/auth/password";
import {
  ConflictError,
  NotFoundError,
  UnauthorizedError,
} from "@/lib/errors";
import { validate } from "@/lib/validation";

import type { ChangePasswordInput } from "@/shared/types";
import { changePasswordSchema } from "@/shared/validation";

import { passwordRepository } from "./password.repository";

export const passwordService = {
  async changePassword(rawInput: ChangePasswordInput): Promise<void> {
    const currentUser = await requireUser();
    const input = validate(changePasswordSchema, rawInput);

    const currentPasswordHash =
      await passwordRepository.getCurrentPasswordHash(currentUser.id);

    if (!currentPasswordHash) {
      throw new NotFoundError("User not found");
    }

    const currentPasswordIsValid = await verifyPassword(
      input.currentPassword,
      currentPasswordHash,
    );

    if (!currentPasswordIsValid) {
      throw new UnauthorizedError("Current password is incorrect");
    }

    const pendingReset =
      await passwordRepository.getPendingPasswordReset(currentUser.id);

    if (pendingReset?.is_expired) {
      throw new ConflictError(
        "Temporary password has expired. Contact an administrator.",
      );
    }

    const passwordHistory =
      await passwordRepository.getPasswordHistory(currentUser.id);

    for (const passwordHash of passwordHistory) {
      if (await verifyPassword(input.newPassword, passwordHash)) {
        throw new ConflictError(
          "This password has already been used. Choose a different password.",
        );
      }
    }

    const newPasswordHash = await hashPassword(input.newPassword);

    const updated = await passwordRepository.updatePassword({
      userId: currentUser.id,
      passwordHash: newPasswordHash,
      passwordResetId: pendingReset?.id ?? null,
    });

    if (!updated) {
      throw new ConflictError(
        "Password could not be changed. Please try again.",
      );
    }

    await AuditService.log({
      userId: currentUser.id,
      action: "password:change",
      entityType: "user",
      entityId: currentUser.id,
    });
  },
};
