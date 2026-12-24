"use client";

import { useState } from "react";
import { useForm } from "react-hook-form";
import { zodResolver } from "@hookform/resolvers/zod";
import {
  Button,
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
  Input,
  Label,
} from "@/components/ui";
import { useLogin } from "../api/hooks/useLogin";
import { AUTH_TEXT } from "../constants/auth-text";
import { loginSchema } from "@/shared/validation/auth.schema";
import { ApiClientError } from "@/shared/api";

import type { LoginSchemaInput as LoginFormData } from "@/shared/validation/auth.schema";

export function LoginForm() {
  const { login } = useLogin();

  const [serverError, setServerError] = useState("");

  const {
    register,
    handleSubmit,
    formState: { errors, isSubmitting },
  } = useForm<LoginFormData>({
    resolver: zodResolver(loginSchema),
    defaultValues: {
      email: "",
      password: "",
    },
  });

  async function onSubmit(values: LoginFormData) {
    try {
      setServerError("");
      await login(values);
    } catch (error) {
      if (
        error instanceof ApiClientError &&
        (error.status === 0 || error.status >= 500)
      ) {
        setServerError(AUTH_TEXT.error.network);
        return;
      }

      if (error instanceof ApiClientError && error.status === 401) {
        setServerError(AUTH_TEXT.error.invalid);
        return;
      }

      setServerError(AUTH_TEXT.error.server);
    }
  }

  return (
    <Card className="mx-auto w-full max-w-md">
      <CardHeader>
        <CardTitle>{AUTH_TEXT.dialog.title}</CardTitle>

        <CardDescription>{AUTH_TEXT.dialog.description}</CardDescription>
      </CardHeader>

      <CardContent>
        <form onSubmit={handleSubmit(onSubmit)} className="space-y-5">
          <div className="space-y-2">
            <Label htmlFor="email">{AUTH_TEXT.dialog.email}</Label>

            <Input
              id="email"
              type="email"
              placeholder={AUTH_TEXT.dialog.emailPlaceholder}
              autoComplete="email"
              {...register("email")}
            />

            {errors.email && (
              <p className="text-sm text-destructive">
                {AUTH_TEXT.validation.email}
              </p>
            )}
          </div>

          <div className="space-y-2">
            <Label htmlFor="password">{AUTH_TEXT.dialog.password}</Label>

            <Input
              id="password"
              type="password"
              autoComplete="current-password"
              {...register("password")}
            />

            {errors.password && (
              <p className="text-sm text-destructive">
                {AUTH_TEXT.validation.password}
              </p>
            )}
          </div>

          {serverError && (
            <p className="text-sm text-destructive">{serverError}</p>
          )}

          <Button type="submit" className="w-full" disabled={isSubmitting}>
            {isSubmitting
              ? AUTH_TEXT.dialog.submitting
              : AUTH_TEXT.dialog.submit}
          </Button>
        </form>
      </CardContent>
    </Card>
  );
}
