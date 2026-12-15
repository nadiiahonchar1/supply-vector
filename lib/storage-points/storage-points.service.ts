import { z } from "zod";

import { AuditService } from "@/lib/audit/audit.service";
import { requireMinRole, requireUser } from "@/lib/auth/permissions";
import { ConflictError, NotFoundError, ValidationError } from "@/lib/errors";
import { validate } from "@/lib/validation";

import {
  storagePointCreateSchema,
  storagePointUpdateSchema,
} from "@/shared/validation";

import type {
  StoragePointCreateInput,
  StoragePointUpdateInput,
} from "@/shared/types";
import type { StoragePointStatus } from "@/shared/constants";
import { storagePointsRepository } from "./storage-points.repository";

type PaginationInput = {
  limit?: number;
  offset?: number;
};

type StoragePointFiltersInput = {
  status?: StoragePointStatus;
  city?: string;
  search?: string;
  pagination?: PaginationInput;
};

const uuidSchema = z.string().uuid();

const storagePointStatusSchema = z.enum(["active", "unavailable", "closed"]);

function validateId(value: string): string {
  try {
    return validate(uuidSchema, value);
  } catch {
    throw new ValidationError("Invalid storage point ID");
  }
}

function getPagination(input?: PaginationInput) {
  const limit = input?.limit ?? 100;
  const offset = input?.offset ?? 0;

  if (
    !Number.isInteger(limit) ||
    limit < 1 ||
    limit > 500 ||
    !Number.isInteger(offset) ||
    offset < 0
  ) {
    throw new ValidationError("Invalid pagination parameters");
  }

  return { limit, offset };
}

function normalizeOptionalText(value?: string): string | undefined {
  const normalized = value?.trim();

  return normalized || undefined;
}

function isUniqueLocationConflict(error: unknown): boolean {
  if (!error || typeof error !== "object") {
    return false;
  }

  const databaseError = error as {
    code?: string;
    constraint?: string;
    message?: string;
  };

  return (
    databaseError.code === "23505" ||
    databaseError.constraint === "uq_storage_points_location" ||
    databaseError.message?.includes("uq_storage_points_location") === true
  );
}

async function executeStoragePointWrite<T>(
  operation: () => Promise<T>,
): Promise<T> {
  try {
    return await operation();
  } catch (error) {
    if (isUniqueLocationConflict(error)) {
      throw new ConflictError(
        "A storage point with this name and address already exists in the city",
      );
    }

    throw error;
  }
}

export const storagePointsService = {
  async getAll(filters?: StoragePointFiltersInput) {
    await requireUser();

    const status = filters?.status
      ? validate(storagePointStatusSchema, filters.status)
      : undefined;

    const city = normalizeOptionalText(filters?.city);
    const search = normalizeOptionalText(filters?.search);

    return storagePointsRepository.getAll({
      status,
      city,
      search,
      pagination: getPagination(filters?.pagination),
    });
  },

  async getById(storagePointId: string) {
    await requireUser();

    const id = validateId(storagePointId);

    const storagePoint = await storagePointsRepository.getById(id);

    if (!storagePoint) {
      throw new NotFoundError("Storage point not found");
    }

    return storagePoint;
  },

  async create(rawInput: StoragePointCreateInput) {
    const user = await requireMinRole("admin");

    const input = validate(storagePointCreateSchema, rawInput);

    const storagePoint = await executeStoragePointWrite(() =>
      storagePointsRepository.create(input, user.id),
    );

    await AuditService.log({
      userId: user.id,
      action: "storage_point:create",
      entityType: "storage_point",
      entityId: storagePoint.id,
      newValues: {
        name: storagePoint.name,
        city: storagePoint.city,
        address: storagePoint.address,
        latitude: storagePoint.latitude,
        longitude: storagePoint.longitude,
      },
    });

    return storagePoint;
  },

  async update(storagePointId: string, rawInput: StoragePointUpdateInput) {
    const user = await requireMinRole("admin");

    const id = validateId(storagePointId);
    const input = validate(storagePointUpdateSchema, rawInput);

    const current = await storagePointsRepository.getById(id);

    if (!current) {
      throw new NotFoundError("Storage point not found");
    }

    const updated = await executeStoragePointWrite(() =>
      storagePointsRepository.update(id, input, user.id),
    );

    if (!updated) {
      throw new NotFoundError("Storage point not found");
    }

    await AuditService.log({
      userId: user.id,
      action: "storage_point:update",
      entityType: "storage_point",
      entityId: updated.id,
      oldValues: {
        name: current.name,
        city: current.city,
        address: current.address,
        latitude: current.latitude,
        longitude: current.longitude,
      },
      newValues: {
        name: updated.name,
        city: updated.city,
        address: updated.address,
        latitude: updated.latitude,
        longitude: updated.longitude,
      },
    });

    return updated;
  },
};
