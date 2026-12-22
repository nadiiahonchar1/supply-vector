"use client";

import { useRouter } from "next/navigation";
import { useForm } from "react-hook-form";
import { zodResolver } from "@hookform/resolvers/zod";
import toast from "react-hot-toast";

import {
  Button,
  Card,
  CardContent,
  CardHeader,
  CardTitle,
  Input,
  Label,
} from "@/components/ui";

import { useChangePassword } from "@/features/profile/api/hooks/useChangePassword";
import { PROFILE_TEXT } from "@/features/profile/constants/profile-text";
import {
  changePasswordFormSchema,
  type ChangePasswordFormValues,
} from "@/features/profile/validation/password.schema";

export function SecurityForm() {
  const router = useRouter();
  const { changePassword } = useChangePassword();

  const {
    register,
    handleSubmit,
    reset,
    formState: { errors, isSubmitting },
  } = useForm<ChangePasswordFormValues>({
    resolver: zodResolver(changePasswordFormSchema),
    defaultValues: {
      currentPassword: "",
      newPassword: "",
      confirmPassword: "",
    },
  });

  async function onSubmit(data: ChangePasswordFormValues) {
    await changePassword({
      currentPassword: data.currentPassword,
      newPassword: data.newPassword,
    });

    reset();

    toast.success(PROFILE_TEXT.toast.passwordChanged);

    router.replace("/profile");
  }

  return (
    <Card>
      <CardHeader>
        <CardTitle>{PROFILE_TEXT.password.title}</CardTitle>
        <p className="text-sm text-muted-foreground">
          {PROFILE_TEXT.password.description}
        </p>
      </CardHeader>

      <CardContent>
        <form
          onSubmit={handleSubmit(onSubmit)}
          className="space-y-5"
          noValidate
        >
          <div className="space-y-2">
            <Label htmlFor="current-password">
              {PROFILE_TEXT.password.current}
            </Label>

            <Input
              id="current-password"
              type="password"
              autoComplete="current-password"
              aria-invalid={Boolean(errors.currentPassword)}
              aria-describedby={
                errors.currentPassword ? "current-password-error" : undefined
              }
              {...register("currentPassword")}
            />

            {errors.currentPassword?.message && (
              <p
                id="current-password-error"
                className="text-sm text-destructive"
              >
                {errors.currentPassword.message}
              </p>
            )}
          </div>

          <div className="space-y-2">
            <Label htmlFor="new-password">{PROFILE_TEXT.password.new}</Label>

            <Input
              id="new-password"
              type="password"
              autoComplete="new-password"
              aria-invalid={Boolean(errors.newPassword)}
              aria-describedby={
                errors.newPassword ? "new-password-error" : undefined
              }
              {...register("newPassword")}
            />

            {errors.newPassword?.message && (
              <p id="new-password-error" className="text-sm text-destructive">
                {errors.newPassword.message}
              </p>
            )}
          </div>

          <div className="space-y-2">
            <Label htmlFor="confirm-password">
              {PROFILE_TEXT.password.confirm}
            </Label>

            <Input
              id="confirm-password"
              type="password"
              autoComplete="new-password"
              aria-invalid={Boolean(errors.confirmPassword)}
              aria-describedby={
                errors.confirmPassword ? "confirm-password-error" : undefined
              }
              {...register("confirmPassword")}
            />

            {errors.confirmPassword?.message && (
              <p
                id="confirm-password-error"
                className="text-sm text-destructive"
              >
                {errors.confirmPassword.message}
              </p>
            )}
          </div>

          <div className="flex justify-end">
            <Button type="submit" disabled={isSubmitting}>
              {isSubmitting
                ? PROFILE_TEXT.password.submitting
                : PROFILE_TEXT.password.submit}
            </Button>
          </div>
        </form>
      </CardContent>
    </Card>
  );
}
