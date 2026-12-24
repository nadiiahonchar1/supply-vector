"use client";

import {
  Sidebar,
  SidebarContent,
  SidebarFooter,
  SidebarHeader,
  SidebarRail,
} from "@/components/ui";
import { Boxes } from "lucide-react";

import { APP_NAME } from "@/shared/constants";
import { APP_SHELL_TEXT } from "../constants/app-shell-text";
import { AppSidebarNav } from "./AppSidebarNav";

export function AppSidebar() {
  return (
    <Sidebar collapsible="icon">
      <SidebarHeader className="border-b">
        <div className="flex h-14 min-w-0 items-center gap-2 px-4">
          <div className="flex size-8 shrink-0 items-center justify-center rounded-md bg-primary text-primary-foreground">
            <Boxes className="size-5" />
          </div>

          <span className="truncate text-lg font-semibold group-data-[collapsible=icon]:hidden">
            {APP_NAME}
          </span>
        </div>
      </SidebarHeader>

      <SidebarContent>
        <AppSidebarNav />
      </SidebarContent>

      <SidebarFooter className="border-t">
        <div className="p-4 text-xs text-muted-foreground">
          {APP_SHELL_TEXT.footer}
        </div>
      </SidebarFooter>

      <SidebarRail />
    </Sidebar>
  );
}
