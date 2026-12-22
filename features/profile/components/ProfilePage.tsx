import {
  ProfileForm,
  ProfileHeader,
  ProfileInfoCard,
  SecurityForm,
} from "@/features/profile/components";
import { PROFILE_TEXT } from "@/features/profile/constants/profile-text";
import type { Profile } from "@/features/profile/types";

type ProfilePageProps = {
  profile: Profile;
  forcePasswordChange?: boolean;
};

export function ProfilePage({
  profile,
  forcePasswordChange = false,
}: ProfilePageProps) {
  return (
    <div className="space-y-8">
      {forcePasswordChange && (
        <div
          role="alert"
          className="rounded-lg border border-accent bg-accent/20 p-4 text-sm text-foreground"
        >
          {PROFILE_TEXT.password.forceChangeNotice}
        </div>
      )}

      <ProfileHeader profile={profile} />

      <div className="grid gap-6 lg:grid-cols-3">
        <div className="min-w-0">
          <ProfileInfoCard profile={profile} />
        </div>

        <div className="min-w-0 space-y-6 lg:col-span-2">
          <ProfileForm />
          <SecurityForm />
        </div>
      </div>
    </div>
  );
}
