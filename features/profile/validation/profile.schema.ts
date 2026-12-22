import { z } from "zod";

import { PROFILE_TEXT } from "@/features/profile/constants/profile-text";

export const updateProfileSchema = z.object({
  first_name: z
    .string()
    .trim()
    .min(1, PROFILE_TEXT.validation.firstNameRequired)
    .min(2, PROFILE_TEXT.validation.firstNameMin)
    .max(50, PROFILE_TEXT.validation.firstNameMax),

  last_name: z
    .string()
    .trim()
    .min(1, PROFILE_TEXT.validation.lastNameRequired)
    .min(2, PROFILE_TEXT.validation.lastNameMin)
    .max(50, PROFILE_TEXT.validation.lastNameMax),
});

export type UpdateProfileFormValues = z.infer<typeof updateProfileSchema>;
