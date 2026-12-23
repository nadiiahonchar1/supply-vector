import type { Metadata } from "next";
import { Inter } from "next/font/google";

import "./globals.css";

import { getAuthSession } from "@/lib/auth/server";
import { AppShell } from "@/features/app-shell";
import { ConnectionErrorPage } from "@/features/connection-error";
import { AppProviders } from "@/providers/AppProviders";
import type { AuthSession } from "@/shared/types";

const inter = Inter({
  variable: "--font-inter",
  subsets: ["latin"],
});

export const dynamic = "force-dynamic";

export const metadata: Metadata = {
  title: "SupplyVector",
  description: "SupplyVector",
};

export default async function RootLayout({
  children,
}: Readonly<{
  children: React.ReactNode;
}>) {
  let currentUser: AuthSession | null = null;
  let hasConnectionError = false;

  try {
    currentUser = await getAuthSession();
  } catch (error) {
    console.error("[RootLayout] Failed to load authentication session:", error);
    hasConnectionError = true;
  }

  return (
    <html lang="uk">
      <body className={`${inter.variable} antialiased`}>
        <AppProviders initialUser={currentUser}>
          {hasConnectionError ? (
            <ConnectionErrorPage />
          ) : (
            <AppShell>{children}</AppShell>
          )}
        </AppProviders>
      </body>
    </html>
  );
}
