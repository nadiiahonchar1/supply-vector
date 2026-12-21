import { randomUUID } from "crypto";
import { z } from "zod";

import { AuditService } from "@/lib/audit/audit.service";
import { requireUser } from "@/lib/auth/permissions";
import { verifyPassword, hashPassword } from "@/lib/auth/password";
import {
  ConflictError,
  NotFoundError,
  UnauthorizedError,
  ValidationError,
  ForbiddenError,
} from "@/lib/errors";
import { validate } from "@/lib/validation";
import { changePasswordSchema } from "@/shared/validation";
import { UserPolicy } from "@/lib/auth";
import { passwordRepository } from "./password.repository";
import { usersRepository } from "@/lib/users/users.repository";
import { generateTemporaryPassword } from "@/lib/utils";
import type { ResetUserPasswordResponse } from "@/shared/types";
import { getCurrentSessionToken } from "./session";

export const passwordService = {
  async changePassword(rawInput: unknown): Promise<void> {
    const currentUser = await requireUser({
      allowPasswordChange: true,
    });
    const input = validate(changePasswordSchema, rawInput);

    const currentPasswordHash = await passwordRepository.getCurrentPasswordHash(
      currentUser.id,
    );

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

    const pendingReset = await passwordRepository.getPendingPasswordReset(
      currentUser.id,
    );

    if (pendingReset?.is_expired) {
      throw new ConflictError(
        "Temporary password has expired. Contact an administrator.",
      );
    }

    const passwordHistory = await passwordRepository.getPasswordHistory(
      currentUser.id,
    );

    for (const passwordHash of passwordHistory) {
      if (await verifyPassword(input.newPassword, passwordHash)) {
        throw new ConflictError(
          "This password has already been used. Choose a different password.",
        );
      }
    }

    const newPasswordHash = await hashPassword(input.newPassword);
    const currentSessionToken = await getCurrentSessionToken();

    const updated = await passwordRepository.updatePassword({
      userId: currentUser.id,
      passwordHash: newPasswordHash,
      passwordResetId: pendingReset?.id ?? null,
      currentSessionToken,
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
  
  async resetUserPassword(
    rawUserId: string,
  ): Promise<ResetUserPasswordResponse> {
    const currentUser = await requireUser();

    let userId: string;

    try {
      userId = validate(z.string().uuid(), rawUserId);
    } catch {
      throw new ValidationError("Invalid user ID");
    }

    const targetUser = await usersRepository.getUserById(userId);

    if (!targetUser) {
      throw new NotFoundError("User not found");
    }

    if (!targetUser.is_active) {
      throw new ConflictError("Cannot reset password for an inactive user");
    }

    if (!UserPolicy.canManageUser(currentUser, targetUser.roles)) {
      throw new ForbiddenError();
    }

    const passwordHistory = await passwordRepository.getPasswordHistory(userId);

    let temporaryPassword = "";
    let isPreviouslyUsed = true;

    while (isPreviouslyUsed) {
      temporaryPassword = generateTemporaryPassword();
      isPreviouslyUsed = false;

      for (const passwordHash of passwordHistory) {
        if (await verifyPassword(temporaryPassword, passwordHash)) {
          isPreviouslyUsed = true;
          break;
        }
      }
    }

    const passwordHash = await hashPassword(temporaryPassword);

    const resetSuccessful = await passwordRepository.resetUserPassword({
      userId,
      passwordHash,
      resetToken: randomUUID(),
    });

    if (!resetSuccessful) {
      throw new ConflictError(
        "Password reset could not be completed. Please try again.",
      );
    }

    await AuditService.log({
      userId: currentUser.id,
      action: "password:reset",
      entityType: "user",
      entityId: userId,
    });

    return { temporaryPassword };
  },
};
