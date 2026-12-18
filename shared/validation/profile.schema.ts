import { z } from "zod";

export const updateProfileSchema = z.object({
  first_name: z.string().trim().min(2).max(50),
  last_name: z.string().trim().min(2).max(50),
});

export type UpdateProfileSchemaInput = z.infer<typeof updateProfileSchema>;
