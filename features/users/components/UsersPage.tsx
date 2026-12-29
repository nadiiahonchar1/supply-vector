"use client";

import { useState } from "react";

import { Button } from "@/components/ui";

import { USERS_TEXT } from "../constants/users-text";
import { CreateUserDialog } from "./dialogs/CreateUserDialog";
import { UsersContent } from "./UsersContent";

export function UsersPage() {
  const [open, setOpen] = useState(false);

  return (
    <div className="space-y-6">
      <div className="flex items-center justify-between gap-4">
        <div>
          <h1 className="text-2xl font-semibold">{USERS_TEXT.title}</h1>

          <p className="text-muted-foreground">{USERS_TEXT.subtitle}</p>
        </div>

        <Button onClick={() => setOpen(true)}>{USERS_TEXT.create}</Button>
      </div>

      <UsersContent />

      <CreateUserDialog open={open} onOpenChange={setOpen} />
    </div>
  );
}
