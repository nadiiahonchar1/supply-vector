"use client";

import { zodResolver } from "@hookform/resolvers/zod";
import { Controller, useForm } from "react-hook-form";

import { Button, Input } from "@/components/ui";
import { ROLES } from "@/shared/constants";
import type { Role } from "@/shared/types";
import {
  createUserSchema,
  type CreateUserSchemaInput,
} from "@/shared/validation";

import { useCreateUser } from "../../api/hooks/useCreateUser";
import { USERS_TEXT } from "../../constants/users-text";

type Props = {
  onSuccess: (temporaryPassword: string) => void;
};

const ROLE_OPTIONS = (Object.values(ROLES) as Role[]).map((role) => ({
  value: role,
  label: USERS_TEXT.role[role],
}));

export function CreateUserForm({ onSuccess }: Props) {
  const {
    register,
    control,
    handleSubmit,
    reset,
    formState: { errors },
  } = useForm<CreateUserSchemaInput>({
    resolver: zodResolver(createUserSchema),
    defaultValues: {
      email: "",
      first_name: "",
      last_name: "",
      roles: [ROLES.OPERATOR],
    },
  });

  const { mutateAsync, isPending, error } = useCreateUser();

  const onSubmit = async (data: CreateUserSchemaInput) => {
    try {
      const result = await mutateAsync(data);

      reset();
      onSuccess(result.temporaryPassword);
    } catch {
      // The mutation error is displayed below.
    }
  };

  return (
    <form onSubmit={handleSubmit(onSubmit)} className="space-y-5">
      <div className="space-y-2">
        <label htmlFor="user-email" className="text-sm font-medium">
          {USERS_TEXT.table.email}
        </label>

        <Input
          id="user-email"
          type="email"
          autoComplete="email"
          {...register("email")}
        />

        {errors.email?.message && (
          <p className="text-sm text-destructive">{errors.email.message}</p>
        )}
      </div>

      <div className="space-y-2">
        <label htmlFor="user-first-name" className="text-sm font-medium">
          {USERS_TEXT.table.first_name}
        </label>

        <Input
          id="user-first-name"
          autoComplete="given-name"
          {...register("first_name")}
        />

        {errors.first_name?.message && (
          <p className="text-sm text-destructive">
            {errors.first_name.message}
          </p>
        )}
      </div>

      <div className="space-y-2">
        <label htmlFor="user-last-name" className="text-sm font-medium">
          {USERS_TEXT.table.last_name}
        </label>

        <Input
          id="user-last-name"
          autoComplete="family-name"
          {...register("last_name")}
        />

        {errors.last_name?.message && (
          <p className="text-sm text-destructive">{errors.last_name.message}</p>
        )}
      </div>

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
        {isPending ? USERS_TEXT.creating : USERS_TEXT.create}
      </Button>
    </form>
  );
}
