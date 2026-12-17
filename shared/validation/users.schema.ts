import { z } from "zod";

import { ROLES } from "@/shared/constants";

const roleSchema = z.enum([
  ROLES.SUPER_ADMIN,
  ROLES.ADMIN,
  ROLES.MANAGER,
  ROLES.OPERATOR,
]);

export const createUserSchema = z.object({
  email: z.string().trim().email().max(255),

  first_name: z.string().trim().min(2).max(50),

  last_name: z.string().trim().min(2).max(50),

  roles: z
    .array(roleSchema)
    .min(1)
    .refine(
      (roles) => new Set(roles).size === roles.length,
      "Roles must be unique",
    ),
});

export const changeUserRolesSchema = z.object({
  roles: z
    .array(roleSchema)
    .min(1)
    .refine(
      (roles) => new Set(roles).size === roles.length,
      "Roles must be unique",
    ),
});

export const updateUserStatusSchema = z.object({
  is_active: z.boolean(),
});

export type CreateUserSchemaInput = z.infer<typeof createUserSchema>;
export type ChangeUserRolesSchemaInput = z.infer<typeof changeUserRolesSchema>;
export type UpdateUserStatusSchemaInput = z.infer<
  typeof updateUserStatusSchema
>;
