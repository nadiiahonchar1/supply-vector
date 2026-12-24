"use client";

import Link from "next/link";
import { usePathname } from "next/navigation";

import {
  SidebarMenu,
  SidebarMenuButton,
  SidebarMenuItem,
} from "@/components/ui";

import { navigation } from "../config/navigation";

export function AppSidebarNav() {
  const pathname = usePathname();

  return (
    <SidebarMenu>
      {navigation.map((item) => {
        const Icon = item.icon;

        const isActive =
          item.href === "/" ? pathname === "/" : pathname.startsWith(item.href);

        return (
          <SidebarMenuItem key={item.href}>
            <SidebarMenuButton
              asChild
              isActive={isActive}
              className="gap-4 px-6 group-data-[collapsible=icon]:mx-auto"
            >
              <Link href={item.href}>
                <Icon className="size-4" />
                <span>{item.title}</span>
              </Link>
            </SidebarMenuButton>
          </SidebarMenuItem>
        );
      })}
    </SidebarMenu>
  );
}
