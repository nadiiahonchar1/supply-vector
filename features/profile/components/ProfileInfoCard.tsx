import {
  Badge,
  Card,
  CardContent,
  CardHeader,
  CardTitle,
} from "@/components/ui";

import { PROFILE_TEXT } from "@/features/profile/constants/profile-text";
import type { Profile } from "@/features/profile/types";
import type { Role } from "@/shared/types";

type ProfileInfoCardProps = {
  profile: Profile;
};

const ROLE_NAMES: Record<Role, string> = {
  superadmin: PROFILE_TEXT.roles.superadmin,
  admin: PROFILE_TEXT.roles.admin,
  manager: PROFILE_TEXT.roles.manager,
  operator: PROFILE_TEXT.roles.operator,
};

export function ProfileInfoCard({ profile }: ProfileInfoCardProps) {
  return (
    <Card>
      <CardHeader>
        <CardTitle>{PROFILE_TEXT.profile.title}</CardTitle>
      </CardHeader>

      <CardContent className="space-y-5">
        <div className="space-y-1.5">
          <p className="text-sm text-muted-foreground">
            {PROFILE_TEXT.profile.status}
          </p>

          <Badge variant={profile.is_active ? "secondary" : "destructive"}>
            {profile.is_active
              ? PROFILE_TEXT.profile.active
              : PROFILE_TEXT.profile.inactive}
          </Badge>
        </div>

        <div className="space-y-1.5">
          <p className="text-sm text-muted-foreground">
            {PROFILE_TEXT.profile.role}
          </p>

          <div className="flex flex-wrap gap-2">
            {profile.roles.map((role) => (
              <Badge key={role} variant="outline">
                {ROLE_NAMES[role]}
              </Badge>
            ))}
          </div>
        </div>

        <div className="space-y-1.5">
          <p className="text-sm text-muted-foreground">
            {PROFILE_TEXT.profile.email}
          </p>

          <p className="break-all text-sm font-medium">{profile.email}</p>
        </div>

        <div className="space-y-1.5">
          <p className="text-sm text-muted-foreground">
            {PROFILE_TEXT.profile.userId}
          </p>

          <p className="break-all font-mono text-xs text-muted-foreground">
            {profile.id}
          </p>
        </div>
      </CardContent>
    </Card>
  );
}
