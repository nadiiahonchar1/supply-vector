import { z } from "zod";

import { PROFILE_TEXT } from "@/features/profile/constants/profile-text";

const nameSchema = (
  requiredMessage: string,
  minMessage: string,
  maxMessage: string,
) =>
  z
    .string()
    .trim()
    .superRefine((value, ctx) => {
      if (!value) {
        ctx.addIssue({
          code: "custom",
          message: requiredMessage,
        });
        return;
      }

      if (value.length < 2) {
        ctx.addIssue({
          code: "custom",
          message: minMessage,
        });
      }

      if (value.length > 50) {
        ctx.addIssue({
          code: "custom",
          message: maxMessage,
        });
      }
    });

export const updateProfileSchema = z.object({
  first_name: nameSchema(
    PROFILE_TEXT.validation.firstNameRequired,
    PROFILE_TEXT.validation.firstNameMin,
    PROFILE_TEXT.validation.firstNameMax,
  ),

  last_name: nameSchema(
    PROFILE_TEXT.validation.lastNameRequired,
    PROFILE_TEXT.validation.lastNameMin,
    PROFILE_TEXT.validation.lastNameMax,
  ),
});

export type UpdateProfileFormValues = z.infer<typeof updateProfileSchema>;
