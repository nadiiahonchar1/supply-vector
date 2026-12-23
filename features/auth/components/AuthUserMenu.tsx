"use client";

import Link from "next/link";
import { LogOut, User } from "lucide-react";

import { useAuth } from "../context/useAuth";
import { useLogout } from "../api/hooks/useLogout";
import { AUTH_TEXT } from "../constants/auth-text";
import { getRoleLabel } from "../constants/role-labels";
import {
  Avatar,
  AvatarFallback,
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from "@/components/ui";

export function AuthUserMenu() {
  const { user } = useAuth();
  const { logout } = useLogout();

  if (!user) {
    return null;
  }

  const fullName = `${user.first_name} ${user.last_name}`;
  const initials = `${user.first_name[0] ?? ""}${user.last_name[0] ?? ""}`;

  return (
    <DropdownMenu>
      <DropdownMenuTrigger asChild>
        <button
          type="button"
          className="flex items-center gap-3 rounded-md px-2 py-1 transition-colors hover:bg-accent"
        >
          <Avatar className="size-9">
            <AvatarFallback>{initials}</AvatarFallback>
          </Avatar>

          <div className="text-left">
            <div className="text-sm font-medium">{fullName}</div>

            <div className="text-xs text-muted-foreground">
              {user.roles.map(getRoleLabel).join(", ")}
            </div>
          </div>
        </button>
      </DropdownMenuTrigger>

      <DropdownMenuContent align="end" className="w-64">
        <DropdownMenuLabel>{user.email}</DropdownMenuLabel>

        <DropdownMenuSeparator />

        <DropdownMenuItem asChild>
          <Link href="/profile">
            <User className="mr-2 size-4" />
            {AUTH_TEXT.userMenu.profile}
          </Link>
        </DropdownMenuItem>

        <DropdownMenuSeparator />

        <DropdownMenuItem onClick={logout}>
          <LogOut className="mr-2 size-4" />
          {AUTH_TEXT.userMenu.logout}
        </DropdownMenuItem>
      </DropdownMenuContent>
    </DropdownMenu>
  );
}
