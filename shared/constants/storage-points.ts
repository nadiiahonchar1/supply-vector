export const STORAGE_POINT_STATUSES = {
  ACTIVE: "active",
  UNAVAILABLE: "unavailable",
  CLOSED: "closed",
} as const;

export const STORAGE_POINT_LIMITS = {
  MAX_REASON_LENGTH: 2_000,
} as const;

export type StoragePointStatus =
  (typeof STORAGE_POINT_STATUSES)[keyof typeof STORAGE_POINT_STATUSES];
