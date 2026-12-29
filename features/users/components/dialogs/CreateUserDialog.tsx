"use client";

import { useState } from "react";

import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
} from "@/components/ui";

import { USERS_TEXT } from "../../constants/users-text";
import { CreateUserForm } from "./CreateUserForm";
import { CreateUserSuccessDialog } from "./CreateUserSuccessDialog";

type Props = {
  open: boolean;
  onOpenChange: (open: boolean) => void;
};

export function CreateUserDialog({ open, onOpenChange }: Props) {
  const [temporaryPassword, setTemporaryPassword] = useState<string | null>(
    null,
  );

  function handleSuccess(password: string) {
    onOpenChange(false);
    setTemporaryPassword(password);
  }

  function handleSuccessDialogChange(nextOpen: boolean) {
    if (!nextOpen) {
      setTemporaryPassword(null);
    }
  }

  return (
    <>
      <Dialog open={open} onOpenChange={onOpenChange}>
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
