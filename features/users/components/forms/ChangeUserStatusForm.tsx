"use client";

import toast from "react-hot-toast";

import { Button } from "@/components/ui";
import type { User } from "@/shared/types";

import { useUpdateUserStatus } from "../../api/hooks/useUpdateUserStatus";
import { USERS_TEXT } from "../../constants/users-text";

type Props = {
  user: User;
  onSuccess: () => void;
};

export function ChangeUserStatusForm({ user, onSuccess }: Props) {
  const { mutateAsync, isPending, error } = useUpdateUserStatus();

  const isActivating = !user.is_active;

  async function handleSubmit() {
    try {
      await mutateAsync({
        userId: user.id,
        is_active: isActivating,
      });

      toast.success(
        isActivating
          ? USERS_TEXT.success_dialog.success_activate
          : USERS_TEXT.success_dialog.success_deactivate,
      );

      onSuccess();
    } catch {
      // The mutation error is displayed below.
    }
  }

  return (
    <div className="space-y-5">
      <p className="text-sm text-muted-foreground">
        {isActivating
          ? USERS_TEXT.actions.action_activate
          : USERS_TEXT.actions.action_deactivate}
      </p>

      {error && <p className="text-sm text-destructive">{error.message}</p>}

      <div className="flex justify-end gap-2">
        <Button
          type="button"
          variant="outline"
          onClick={onSuccess}
          disabled={isPending}
        >
          {USERS_TEXT.actions.cancel}
        </Button>

        <Button type="button" onClick={handleSubmit} disabled={isPending}>
          {isPending
            ? USERS_TEXT.loading
            : isActivating
              ? USERS_TEXT.actions.activate
              : USERS_TEXT.actions.deactivate}
        </Button>
      </div>
    </div>
  );
}
