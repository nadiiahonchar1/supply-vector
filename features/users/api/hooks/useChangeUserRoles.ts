import { useMutation, useQueryClient } from "@tanstack/react-query";

import { usersApi } from "../users.api";

import type { ChangeUserRolesInput, User } from "@/shared/types";

type ChangeUserRolesVariables = {
  userId: string;
} & ChangeUserRolesInput;

export function useChangeUserRoles() {
  const queryClient = useQueryClient();

  return useMutation<User, Error, ChangeUserRolesVariables>({
    mutationFn: ({ userId, roles }) =>
      usersApi.changeUserRoles(userId, { roles }),

    onSuccess: () => {
      queryClient.invalidateQueries({
        queryKey: ["users"],
      });
    },
  });
}
