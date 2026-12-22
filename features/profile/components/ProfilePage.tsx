import { ProfileForm } from "./ProfileForm";
import { ProfileHeader } from "./ProfileHeader";
import { ProfileInfoCard } from "./ProfileInfoCard";
import { SecurityForm } from "./SecurityForm";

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
    <main className="space-y-8">
      <div className="space-y-2">
        <h1 className="text-2xl font-semibold tracking-tight text-foreground sm:text-3xl">
          {PROFILE_TEXT.page.title}
        </h1>

        <p className="text-sm text-muted-foreground">
          {PROFILE_TEXT.page.description}
        </p>
      </div>

      {forcePasswordChange && (
        <div
          role="alert"
          className="rounded-lg border border-accent bg-accent/20 p-4 text-sm text-accent-foreground"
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
    </main>
  );
}
