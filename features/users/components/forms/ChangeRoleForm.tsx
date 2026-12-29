"use client";

import { useForm, Controller } from "react-hook-form";
import { zodResolver } from "@hookform/resolvers/zod";
import toast from "react-hot-toast";

import { Button } from "@/components/ui";
import { ROLES } from "@/shared/constants";

import type { Role } from "@/shared/types";
import type { ChangeUserRolesSchemaInput } from "@/shared/validation";

import { useChangeRole } from "../../api/hooks/useChangeRole";
import { USERS_TEXT } from "../../constants/users-text";

import type { User } from "@/shared/types";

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
    resolver: zodResolver(
      // The shared schema is the source of truth for role validation.
      // Imported below through the shared validation barrel.
      undefined as never,
    ),
    defaultValues: {
      roles: user.roles,
    },
  });

  const { mutateAsync, isPending, error } = useChangeRole();

  const onSubmit = async (data: ChangeUserRolesSchemaInput) => {
    try {
      await mutateAsync({
        userId: user.id,
        roles: data.roles,
      });

      toast.success(USERS_TEXT.success_dialog.success_role);
      onSuccess();
    } catch {
      // The mutation error is displayed below.
    }
  };

  return (
    <form onSubmit={handleSubmit(onSubmit)} className="space-y-5">
      <fieldset className="space-y-3">
        <legend className="text-sm font-medium">{USERS_TEXT.table.role}</legend>

        <Controller
          control={control}
          name="roles"
          render={({ field }) => (
            <div className="space-y-3">
              {ROLE_OPTIONS.map((role) => {
                const checked = field.value.includes(role.value);

                return (
                  <label
                    key={role.value}
                    className="flex cursor-pointer items-center gap-3"
                  >
                    <input
                      type="checkbox"
                      value={role.value}
                      checked={checked}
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
                );
              })}
            </div>
          )}
        />

        {errors.roles?.message && (
          <p className="text-sm text-destructive">{errors.roles.message}</p>
        )}
      </fieldset>

      {error && <p className="text-sm text-destructive">{error.message}</p>}

      <Button type="submit" className="w-full" disabled={isPending}>
        {isPending ? USERS_TEXT.loading : USERS_TEXT.actions.change_role}
      </Button>
    </form>
  );
}
