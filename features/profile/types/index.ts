export type {
  CurrentUser as Profile,
  UpdateProfileInput,
} from "@/shared/types";

export type ChangePasswordInput = {
  currentPassword: string;
  newPassword: string;
};
