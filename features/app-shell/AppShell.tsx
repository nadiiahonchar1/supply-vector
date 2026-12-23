"use client";

import type { ReactNode } from "react";
import { usePathname } from "next/navigation";

import { SidebarInset, SidebarProvider } from "@/components/ui";
import { AppHeader } from "./components/AppHeader";
import { AppSidebar } from "./components/AppSidebar";

type AppShellProps = {
  children: ReactNode;
};

export function AppShell({ children }: AppShellProps) {
  const pathname = usePathname();

  const isStandalonePage =
    pathname === "/login" ||
    pathname.startsWith("/login/") ||
    pathname === "/connection-error" ||
    pathname.startsWith("/connection-error/");

  if (isStandalonePage) {
    return children;
  }

  return (
    <SidebarProvider>
      <AppSidebar />

      <SidebarInset>
        <AppHeader />

        <main className="flex flex-1 flex-col p-6">{children}</main>
      </SidebarInset>
    </SidebarProvider>
  );
}
