"use client";

import { useState } from "react";

import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
} from "@/components/ui";

import { CreateUserForm } from "./CreateUserForm";
import { CreateUserSuccessDialog } from "./CreateUserSuccessDialog";
import { USERS_TEXT } from "../../constants/users-text";

export function CreateUserDialog() {
  const [open, setOpen] = useState(false);
  const [temporaryPassword, setTemporaryPassword] = useState<string | null>(
    null,
  );

  function handleSuccess(password: string) {
    setOpen(false);
    setTemporaryPassword(password);
  }

  function handleSuccessDialogChange(nextOpen: boolean) {
    if (!nextOpen) {
      setTemporaryPassword(null);
    }
  }

  return (
    <>
      <Dialog open={open} onOpenChange={setOpen}>
        <DialogContent className="sm:max-w-lg">
          <DialogHeader>
            <DialogTitle>{USERS_TEXT.creating}</DialogTitle>
          </DialogHeader>

          <CreateUserForm onSuccess={handleSuccess} />
        </DialogContent>
      </Dialog>

      <CreateUserSuccessDialog
        open={temporaryPassword !== null}
        temporaryPassword={temporaryPassword ?? ""}
        onOpenChange={handleSuccessDialogChange}
      />
    </>
  );
}
