"use client";

import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
} from "@/components/ui";
import type { User } from "@/shared/types";

import { ChangeRoleForm } from "../forms/ChangeRoleForm";
import { USERS_TEXT } from "../../constants/users-text";

type Props = {
  user: User;
  open: boolean;
  onOpenChange: (open: boolean) => void;
};

export function ChangeRoleDialog({ user, open, onOpenChange }: Props) {
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="sm:max-w-lg">
        <DialogHeader>
          <DialogTitle>{USERS_TEXT.actions.change_roles}</DialogTitle>
        </DialogHeader>

        <ChangeRoleForm user={user} onSuccess={() => onOpenChange(false)} />
      </DialogContent>
    </Dialog>
  );
}
