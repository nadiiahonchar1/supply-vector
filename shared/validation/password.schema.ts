import { z } from "zod";

import { MIN_PASSWORD_LENGTH } from "@/shared/constants";

export const changePasswordSchema = z
  .object({
    currentPassword: z.string().min(1).max(128),
    newPassword: z.string().min(MIN_PASSWORD_LENGTH).max(128),
  })
  .refine((data) => data.currentPassword !== data.newPassword, {
    message: "New password must differ from the current password",
    path: ["newPassword"],
  });

export type ChangePasswordSchemaInput = z.infer<typeof changePasswordSchema>;
