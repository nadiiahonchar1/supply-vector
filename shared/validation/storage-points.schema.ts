import { z } from "zod";

import {
  STORAGE_POINT_LIMITS,
  STORAGE_POINT_STATUSES,
} from "@/shared/constants/storage-points";

const uuidSchema = z.string().uuid();

const coordinateFields = {
  latitude: z.number().min(-90).max(90).nullable().optional(),
  longitude: z.number().min(-180).max(180).nullable().optional(),
};

const storagePointFields = {
  name: z.string().trim().min(1),
  city: z.string().trim().min(1),
  address: z.string().trim().min(1),
  ...coordinateFields,
};

const hasCoordinatePair = (input: {
  latitude?: number | null;
  longitude?: number | null;
}) => {
  return (
    (input.latitude == null && input.longitude == null) ||
    (typeof input.latitude === "number" && typeof input.longitude === "number")
  );
};

// -----------------------------------------------------
// CREATE STORAGE POINT
// -----------------------------------------------------

export const storagePointCreateSchema = z
  .object(storagePointFields)
  .refine(hasCoordinatePair, {
    message: "Latitude and longitude must be provided together.",
    path: ["latitude"],
  });

// -----------------------------------------------------
// UPDATE STORAGE POINT
// -----------------------------------------------------

export const storagePointUpdateSchema = z
  .object(storagePointFields)
  .partial()
  .refine((input) => Object.keys(input).length > 0, {
    message: "At least one field must be provided.",
  })
  .refine(
    (input) =>
      (input.latitude === undefined && input.longitude === undefined) ||
      (input.latitude !== undefined && input.longitude !== undefined),
    {
      message: "Latitude and longitude must be updated together.",
      path: ["latitude"],
    },
  );

// -----------------------------------------------------
// STORAGE POINT RESPONSIBLE
// -----------------------------------------------------

export const storagePointResponsibleSchema = z.object({
  employeeId: uuidSchema,

  validFrom: z.iso.date().optional(),

  validUntil: z.iso.date().optional(),
});

// -----------------------------------------------------
// STORAGE POINT STATUS
// -----------------------------------------------------

export const storagePointStatusSchema = z.object({
  status: z.enum([
    STORAGE_POINT_STATUSES.ACTIVE,
    STORAGE_POINT_STATUSES.UNAVAILABLE,
  ]),

  reason: z.string().trim().min(1).max(STORAGE_POINT_LIMITS.MAX_REASON_LENGTH),
});

// -----------------------------------------------------
// CLOSE STORAGE POINT
// -----------------------------------------------------

export const storagePointCloseSchema = z.object({
  reason: z.string().trim().min(1).max(STORAGE_POINT_LIMITS.MAX_REASON_LENGTH),
});

// -----------------------------------------------------
// REOPEN STORAGE POINT
// -----------------------------------------------------

export const storagePointReopenSchema = z.object({
  status: z.enum([
    STORAGE_POINT_STATUSES.ACTIVE,
    STORAGE_POINT_STATUSES.UNAVAILABLE,
  ]),

  reason: z.string().trim().min(1).max(STORAGE_POINT_LIMITS.MAX_REASON_LENGTH),
});
