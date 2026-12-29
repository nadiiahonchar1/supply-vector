"use client";

import { zodResolver } from "@hookform/resolvers/zod";
import { Controller, useForm } from "react-hook-form";
import toast from "react-hot-toast";

import { Button } from "@/components/ui";
import { ROLES } from "@/shared/constants";
import type { Role, User } from "@/shared/types";
import {
  changeUserRolesSchema,
  type ChangeUserRolesSchemaInput,
} from "@/shared/validation";

import { useChangeUserRoles } from "../../api/hooks/useChangeUserRoles";
import { USERS_TEXT } from "../../constants/users-text";

type Props = {
  user: User;
  onSuccess: () => void;
};

const ROLE_OPTIONS = (Object.values(ROLES) as Role[]).map((role) => ({
  value: role,
  label: USERS_TEXT.role[role],
}));

export function ChangeRoleForm({ user, onSuccess }: Props) {
  const {
    control,
    handleSubmit,
    formState: { errors },
  } = useForm<ChangeUserRolesSchemaInput>({
    resolver: zodResolver(changeUserRolesSchema),
    defaultValues: {
      roles: user.roles,
    },
  });

  const { mutateAsync, isPending, error } = useChangeUserRoles();

  const onSubmit = async (data: ChangeUserRolesSchemaInput) => {
    try {
      await mutateAsync({
        userId: user.id,
        roles: data.roles,
      });

      toast.success(USERS_TEXT.success_dialog.success_roles);
      onSuccess();
    } catch {
      // The mutation error is displayed below.
    }
  };

  return (
    <form onSubmit={handleSubmit(onSubmit)} className="space-y-5">
      <fieldset className="space-y-3">
        <legend className="text-sm font-medium">
          {USERS_TEXT.table.roles}
        </legend>

        <Controller
          control={control}
          name="roles"
          render={({ field }) => (
            <div className="space-y-3">
              {ROLE_OPTIONS.map((role) => (
                <label
                  key={role.value}
                  className="flex cursor-pointer items-center gap-3"
                >
                  <input
                    type="checkbox"
                    value={role.value}
                    checked={field.value.includes(role.value)}
                    onChange={(event) => {
                      const nextRoles = event.target.checked
                        ? [...field.value, role.value]
                        : field.value.filter(
                            (currentRole) => currentRole !== role.value,
                          );

                      field.onChange(nextRoles);
                    }}
                    className="size-4 rounded border-input accent-primary"
                  />

                  <span className="text-sm">{role.label}</span>
                </label>
              ))}
            </div>
          )}
        />

        {errors.roles?.message && (
          <p className="text-sm text-destructive">{errors.roles.message}</p>
        )}
      </fieldset>

      {error && <p className="text-sm text-destructive">{error.message}</p>}

      <Button type="submit" className="w-full" disabled={isPending}>
        {isPending ? USERS_TEXT.loading : USERS_TEXT.actions.change_roles}
      </Button>
    </form>
  );
}
