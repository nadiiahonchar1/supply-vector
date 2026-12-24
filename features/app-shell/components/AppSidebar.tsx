"use client";

import {
  Sidebar,
  SidebarContent,
  SidebarFooter,
  SidebarHeader,
  SidebarRail,
} from "@/components/ui";
import Image from "next/image";

import brandIcon from "@/app/(public)/assets/icon-128.png";
import { APP_NAME } from "@/shared/constants";
import { APP_SHELL_TEXT } from "../constants/app-shell-text";
import { AppSidebarNav } from "./AppSidebarNav";

export function AppSidebar() {
  return (
    <Sidebar collapsible="icon">
      <SidebarHeader className="h-16 shrink-0 border-b p-0">
        <div className="flex h-full min-w-0 items-center gap-2 px-4 group-data-[collapsible=icon]:justify-center group-data-[collapsible=icon]:px-0">
          <Image
            src={brandIcon}
            alt="SupplyVector"
            width={32}
            height={32}
            className="size-8 shrink-0 object-contain"
          />
          <span className="truncate text-lg font-semibold group-data-[collapsible=icon]:hidden">
            {APP_NAME}
          </span>
        </div>
      </SidebarHeader>

      <SidebarContent>
        <AppSidebarNav />
      </SidebarContent>

      <SidebarFooter className="border-t ">
        <div className="p-4 text-xs text-muted-foreground">
          {APP_SHELL_TEXT.footer}
        </div>
      </SidebarFooter>

      <SidebarRail />
    </Sidebar>
  );
}
