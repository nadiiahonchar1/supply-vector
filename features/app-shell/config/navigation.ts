import { Boxes, Home, Users } from "lucide-react";

import { APP_SHELL_TEXT } from "../constants/app-shell-text";
import type { NavigationItem } from "../types";

export const navigation: NavigationItem[] = [
  {
    title: APP_SHELL_TEXT.navigation.home,
    href: "/",
    icon: Home,
  },
  {
    title: APP_SHELL_TEXT.navigation.inventory,
    href: "/inventory",
    icon: Boxes,
  },
  {
    title: APP_SHELL_TEXT.navigation.users,
    href: "/users",
    icon: Users,
  },
];
