import type { LucideIcon } from "lucide-react";

import type { Permission } from "@/shared/types";

export type NavigationItem = {
  title: string;
  href: string;
  icon: LucideIcon;
  permission?: Permission;
};
