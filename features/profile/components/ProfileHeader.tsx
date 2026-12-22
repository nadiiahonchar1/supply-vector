import { Avatar, AvatarFallback, Badge } from "@/components/ui";

import { PROFILE_TEXT } from "@/features/profile/constants/profile-text";
import type { Profile } from "@/features/profile/types";
import type { Role } from "@/shared/types";

type ProfileHeaderProps = {
  profile: Profile;
};

const ROLE_NAMES: Record<Role, string> = {
  superadmin: PROFILE_TEXT.roles.superadmin,
  admin: PROFILE_TEXT.roles.admin,
  manager: PROFILE_TEXT.roles.manager,
  operator: PROFILE_TEXT.roles.operator,
};

function getInitials(firstName: string, lastName: string): string {
  return `${firstName.trim().charAt(0)}${lastName.trim().charAt(0)}`.toUpperCase();
}

export function ProfileHeader({ profile }: ProfileHeaderProps) {
  return (
    <header className="flex flex-col gap-4 sm:flex-row sm:items-center sm:gap-5">
      <Avatar className="size-16 shrink-0 sm:size-20">
        <AvatarFallback className="text-lg font-semibold sm:text-xl">
          {getInitials(profile.first_name, profile.last_name)}
        </AvatarFallback>
      </Avatar>

      <div className="min-w-0 space-y-2">
        <h2 className="text-xl font-semibold tracking-tight text-foreground sm:text-2xl">
          {profile.first_name} {profile.last_name}
        </h2>

        <p className="break-all text-sm text-muted-foreground">
          {profile.email}
        </p>

        <div className="flex flex-wrap gap-2">
          {profile.roles.map((role) => (
            <Badge key={role} variant="secondary">
              {ROLE_NAMES[role]}
            </Badge>
          ))}
        </div>
      </div>
    </header>
  );
}
