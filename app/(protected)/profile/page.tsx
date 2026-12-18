import { ProfilePage } from "@/features/profile";
import { profileService } from "@/lib/profile";

type PageProps = {
  searchParams: Promise<{ forceChange?: string }>;
};

export default async function Page({ searchParams }: PageProps) {
  const profile = await profileService.getProfile();
  const { forceChange } = await searchParams;

  return (
    <ProfilePage profile={profile} forcePasswordChange={forceChange === "1"} />
  );
}
