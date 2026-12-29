import {
  Table,
  TableBody,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui";
import type { User } from "@/shared/types";

import { USERS_TEXT } from "../constants/users-text";
import { UserRow } from "./UserRow";

type Props = {
  users: User[];
};

export function UsersTable({ users }: Props) {
  return (
    <Table>
      <TableHeader>
        <TableRow>
          <TableHead>{USERS_TEXT.table.first_name}</TableHead>
          <TableHead>{USERS_TEXT.table.last_name}</TableHead>
          <TableHead>{USERS_TEXT.table.email}</TableHead>
          <TableHead>{USERS_TEXT.table.roles}</TableHead>
          <TableHead>{USERS_TEXT.table.status}</TableHead>
          <TableHead className="w-[64px] text-right">
            {USERS_TEXT.table.actions}
          </TableHead>
        </TableRow>
      </TableHeader>

      <TableBody>
        {users.map((user) => (
          <UserRow key={user.id} user={user} />
        ))}
      </TableBody>
    </Table>
  );
}
