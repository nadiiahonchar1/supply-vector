import { z } from "zod";

import { PROFILE_TEXT } from "@/features/profile/constants/profile-text";
import { MIN_PASSWORD_LENGTH } from "@/shared/constants";

export const changePasswordFormSchema = z
  .object({
    currentPassword: z
      .string()
      .min(1, PROFILE_TEXT.validation.currentPasswordRequired),

    newPassword: z.string().superRefine((value, ctx) => {
      if (!value) {
        ctx.addIssue({
          code: "custom",
          message: PROFILE_TEXT.validation.newPasswordRequired,
        });
        return;
      }

      if (value.length < MIN_PASSWORD_LENGTH) {
        ctx.addIssue({
          code: "custom",
          message: PROFILE_TEXT.password.minimumLength,
        });
      }
    }),

    confirmPassword: z
      .string()
      .min(1, PROFILE_TEXT.validation.confirmPasswordRequired),
  })
  .refine(
    (data) =>
      !data.newPassword ||
      !data.confirmPassword ||
      data.newPassword === data.confirmPassword,
    {
      path: ["confirmPassword"],
      message: PROFILE_TEXT.validation.passwordsDoNotMatch,
    },
  );

export type ChangePasswordFormValues = z.infer<typeof changePasswordFormSchema>;
