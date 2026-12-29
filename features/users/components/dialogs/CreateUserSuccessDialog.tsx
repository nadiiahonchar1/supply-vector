"use client";

import {
  Button,
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
} from "@/components/ui";

import { USERS_TEXT } from "../../constants/users-text";

type Props = {
  open: boolean;
  temporaryPassword: string;
  onOpenChange: (open: boolean) => void;
};

export function CreateUserSuccessDialog({
  open,
  temporaryPassword,
  onOpenChange,
}: Props) {
  async function handleCopy() {
    try {
      await navigator.clipboard.writeText(temporaryPassword);
    } catch {
      // Clipboard access may be unavailable.
    }
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>{USERS_TEXT.success_dialog.success}</DialogTitle>
        </DialogHeader>

        <div className="space-y-4">
          <p className="text-sm text-muted-foreground">
            {USERS_TEXT.success_dialog.message}
          </p>

          <div className="space-y-2">
            <p className="text-sm font-medium">
              {USERS_TEXT.success_dialog.temporary_password}
            </p>

            <div className="rounded-md border bg-muted p-3 font-mono text-sm break-all">
              {temporaryPassword}
            </div>
          </div>

          <div className="flex justify-end gap-2">
            <Button type="button" variant="outline" onClick={handleCopy}>
              {USERS_TEXT.success_dialog.copy}
            </Button>

            <Button type="button" onClick={() => onOpenChange(false)}>
              {USERS_TEXT.success_dialog.close}
            </Button>
          </div>
        </div>
      </DialogContent>
    </Dialog>
  );
}
