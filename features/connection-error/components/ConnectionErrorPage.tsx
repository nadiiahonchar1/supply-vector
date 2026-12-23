"use client";

import { CONNECTION_ERROR_TEXT } from "../constants/connection-error-text";

export function ConnectionErrorPage() {
  return (
    <main className="flex min-h-screen items-center justify-center bg-background px-6 py-12">
      <section className="w-full max-w-md rounded-xl border border-border bg-card p-8 text-center shadow-sm">
        <div className="mx-auto mb-6 flex size-16 items-center justify-center rounded-full bg-poppy-50 text-poppy-600">
          <svg
            aria-hidden="true"
            className="size-8"
            fill="none"
            viewBox="0 0 24 24"
            stroke="currentColor"
            strokeWidth={1.7}
          >
            <path
              strokeLinecap="round"
              strokeLinejoin="round"
              d="M18.36 5.64a9 9 0 0 0-12.72 0m12.72 12.72a9 9 0 0 1-12.72 0M9 9l6 6m0-6-6 6"
            />
          </svg>
        </div>

        <h1 className="text-xl font-semibold text-foreground">
          {CONNECTION_ERROR_TEXT.title}
        </h1>

        <p className="mt-3 text-sm leading-6 text-muted-foreground">
          {CONNECTION_ERROR_TEXT.description}
        </p>

        <button
          type="button"
          onClick={() => window.location.assign("/")}
          className="mt-7 inline-flex min-h-10 w-full items-center justify-center rounded-md bg-primary px-4 py-2 text-sm font-medium text-primary-foreground transition-colors hover:bg-sage-700 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-ring"
        >
          {CONNECTION_ERROR_TEXT.retry}
        </button>
      </section>
    </main>
  );
}
