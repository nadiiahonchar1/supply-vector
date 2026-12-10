export const ROLES = {
  SUPER_ADMIN: "superadmin",
  ADMIN: "admin",
  MANAGER: "manager",
  OPERATOR: "operator",
} as const;

export const ROLE_HIERARCHY = {
  superadmin: 4,
  admin: 3,
  manager: 2,
  operator: 1,
} as const;
