import { useMutation, useQueryClient } from "@tanstack/react-query";

import { usersApi } from "../users.api";

import type { UpdateUserStatusInput, User } from "@/shared/types";

type UpdateUserStatusVariables = {
  userId: string;
} & UpdateUserStatusInput;

export function useUpdateUserStatus() {
  const queryClient = useQueryClient();

  return useMutation<User, Error, UpdateUserStatusVariables>({
    mutationFn: ({ userId, is_active }) =>
      usersApi.updateStatus(userId, { is_active }),

    onSuccess: () => {
      queryClient.invalidateQueries({
        queryKey: ["users"],
      });
    },
  });
}
