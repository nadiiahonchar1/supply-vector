"use client";

import { useState } from "react";

import { useUsers } from "../api/hooks/useUsers";
import { USERS_TEXT } from "../constants/users-text";
import { PaginationBar } from "./PaginationBar";
import { UsersTable } from "./UsersTable";

export function UsersContent() {
  const [page, setPage] = useState(1);

  const { data, isLoading, isError, error } = useUsers(page);

  if (isLoading) {
    return <p>{USERS_TEXT.loading}</p>;
  }

  if (isError) {
    return <p role="alert">{error.message || USERS_TEXT.error.loading}</p>;
  }

  if (!data?.users.length) {
    return <p>{USERS_TEXT.error.empty_user}</p>;
  }

  return (
    <div className="space-y-4">
      <UsersTable users={data.users} />

      <PaginationBar
        page={data.page}
        totalPages={data.totalPages}
        onPageChange={setPage}
      />
    </div>
  );
}
