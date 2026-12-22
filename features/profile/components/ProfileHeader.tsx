import { Avatar, AvatarFallback, Badge } from "@/components/ui";

import { PROFILE_TEXT } from "@/features/profile/constants/profile-text";
import type { Profile } from "@/features/profile/types";

type ProfileHeaderProps = {
  profile: Profile;
};

function getInitials(firstName: string, lastName: string): string {
  return `${firstName.trim().charAt(0)}${lastName.trim().charAt(0)}`.toUpperCase();
}

export function ProfileHeader({ profile }: ProfileHeaderProps) {
  const roleNames: Record<string, string> = PROFILE_TEXT.roles;

  return (
    <header className="flex flex-col gap-4 sm:flex-row sm:items-center sm:gap-5">
      <Avatar className="size-16 shrink-0 sm:size-20">
        <AvatarFallback className="text-lg font-semibold sm:text-xl">
          {getInitials(profile.first_name, profile.last_name)}
        </AvatarFallback>
      </Avatar>

      <div className="min-w-0 space-y-2">
        <h1 className="text-2xl font-semibold tracking-tight text-foreground sm:text-3xl">
          {profile.first_name} {profile.last_name}
        </h1>

        <p className="break-all text-sm text-muted-foreground">
          {profile.email}
        </p>

        <div className="flex flex-wrap gap-2">
          {profile.roles.map((role) => (
            <Badge key={role} variant="secondary">
              {roleNames[role] ?? role}
            </Badge>
          ))}
        </div>
      </div>
    </header>
  );
}
