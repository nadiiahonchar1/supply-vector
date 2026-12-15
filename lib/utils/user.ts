type UserName = {
  first_name: string;
  last_name: string;
};

export function getUserFullName(user: UserName): string {
  return `${user.first_name} ${user.last_name}`;
}

export function getUserInitials(user: UserName): string {
  return `${user.first_name[0] ?? ""}${user.last_name[0] ?? ""}`;
}