export {
  loginSchema,
  loginSchema as loginFormSchema,
} from "@/shared/validation/auth.schema";

export type LoginFormData = {
  email: string;
  password: string;
};
