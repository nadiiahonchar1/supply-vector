"use client";

import { useEffect } from "react";
import { useForm } from "react-hook-form";
import { useRouter } from "next/navigation";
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

import { useAuth } from "@/features/auth";
import { useUpdateProfile } from "@/features/profile/api/hooks/useUpdateProfile";
import { PROFILE_TEXT } from "@/features/profile/constants/profile-text";
import {
  updateProfileSchema,
  type UpdateProfileFormValues,
} from "@/features/profile/validation/profile.schema";
import { ApiClientError } from "@/shared/api";

function getProfileErrorMessage(error: unknown): string {
  if (error instanceof ApiClientError && error.status === 404) {
    return PROFILE_TEXT.error.profileNotFound;
  }

  return PROFILE_TEXT.error.generic;
}

export function ProfileForm() {
  const { user, setUser } = useAuth();
  const { updateProfile } = useUpdateProfile();
  const router = useRouter();

  const {
    register,
    handleSubmit,
    reset,
    formState: { errors, isSubmitting },
  } = useForm<UpdateProfileFormValues>({
    resolver: zodResolver(updateProfileSchema),
    defaultValues: {
      first_name: "",
      last_name: "",
    },
  });

  useEffect(() => {
    if (!user) return;

    reset({
      first_name: user.first_name,
      last_name: user.last_name,
    });
  }, [user, reset]);

  async function onSubmit(data: UpdateProfileFormValues) {
    try {
      const updatedUser = await updateProfile(data);

      if (user) {
        setUser({
          ...user,
          first_name: updatedUser.first_name,
          last_name: updatedUser.last_name,
        });
      }

      toast.success(PROFILE_TEXT.toast.profileUpdated);
      router.refresh();
    } catch (error) {
      toast.error(getProfileErrorMessage(error));
    }
  }

  if (!user) {
    return (
      <p className="text-sm text-muted-foreground" role="status">
        {PROFILE_TEXT.common.loading}
      </p>
    );
  }

  return (
    <Card>
      <CardHeader>
        <CardTitle>{PROFILE_TEXT.edit.title}</CardTitle>
        <p className="text-sm text-muted-foreground">
          {PROFILE_TEXT.edit.description}
        </p>
      </CardHeader>

      <CardContent>
        <form
          onSubmit={handleSubmit(onSubmit)}
          className="space-y-5"
          noValidate
        >
          <div className="space-y-2">
            <Label htmlFor="profile-first-name">
              {PROFILE_TEXT.profile.firstName}
            </Label>

            <Input
              id="profile-first-name"
              autoComplete="given-name"
              aria-invalid={Boolean(errors.first_name)}
              aria-describedby={
                errors.first_name ? "profile-first-name-error" : undefined
              }
              {...register("first_name")}
            />

            {errors.first_name?.message && (
              <p
                id="profile-first-name-error"
                className="text-sm text-destructive"
              >
                {errors.first_name.message}
              </p>
            )}
          </div>

          <div className="space-y-2">
            <Label htmlFor="profile-last-name">
              {PROFILE_TEXT.profile.lastName}
            </Label>

            <Input
              id="profile-last-name"
              autoComplete="family-name"
              aria-invalid={Boolean(errors.last_name)}
              aria-describedby={
                errors.last_name ? "profile-last-name-error" : undefined
              }
              {...register("last_name")}
            />

            {errors.last_name?.message && (
              <p
                id="profile-last-name-error"
                className="text-sm text-destructive"
              >
                {errors.last_name.message}
              </p>
            )}
          </div>

          <div className="flex justify-end">
            <Button type="submit" disabled={isSubmitting}>
              {isSubmitting
                ? PROFILE_TEXT.edit.submitting
                : PROFILE_TEXT.edit.submit}
            </Button>
          </div>
        </form>
      </CardContent>
    </Card>
  );
}
