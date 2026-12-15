import { AuditService } from "@/lib/audit";
import { ConflictError, NotFoundError, ValidationError } from "@/lib/errors";
import { requireMinRole, requireUser } from "@/lib/auth/permissions";
import { validate } from "@/lib/validation/validate";
import type { StoragePointResponsibleInput } from "@/shared/types";
import { storagePointResponsibleSchema } from "@/shared/validation";
import { storagePointResponsiblesRepository } from "./storage-point-responsibles.repository";
import { sql } from "@/db";

function isUuid(value: string): boolean {
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(
    value,
  );
}

function isValidDate(value: string): boolean {
  return (
    /^\d{4}-\d{2}-\d{2}$/.test(value) &&
    !Number.isNaN(Date.parse(`${value}T00:00:00.000Z`)) &&
    new Date(`${value}T00:00:00.000Z`).toISOString().slice(0, 10) === value
  );
}

export const storagePointResponsiblesService = {
  async getAll(storagePointId: string, includeHistory = false) {
    await requireUser();

    if (!isUuid(storagePointId)) {
      throw new ValidationError("Invalid storage point ID");
    }

    const points = await sql`
      SELECT id
      FROM storage_points
      WHERE id = ${storagePointId}
      LIMIT 1
    `;

    if (!points[0]) {
      throw new NotFoundError("Storage point not found");
    }

    return storagePointResponsiblesRepository.getByStoragePointId(
      storagePointId,
      includeHistory,
    );
  },

  async assign(storagePointId: string, data: unknown) {
    const user = await requireMinRole("admin");

    if (!isUuid(storagePointId)) {
      throw new ValidationError("Invalid storage point ID");
    }

    const input: StoragePointResponsibleInput = validate(
      storagePointResponsibleSchema,
      data,
    );

    const validFrom = input.validFrom ?? new Date().toISOString().slice(0, 10);
    const validUntil = input.validUntil ?? null;

    if (
      !isValidDate(validFrom) ||
      (validUntil !== null && !isValidDate(validUntil))
    ) {
      throw new ValidationError("Invalid responsibility period");
    }

    if (validUntil && validUntil < validFrom) {
      throw new ValidationError(
        "The end date cannot be earlier than the start date",
      );
    }

    const points = await sql`
      SELECT id
      FROM storage_points
      WHERE id = ${storagePointId}
      LIMIT 1
    `;

    if (!points[0]) {
      throw new NotFoundError("Storage point not found");
    }

    let responsible;

    try {
      responsible = await storagePointResponsiblesRepository.assign({
        storagePointId,
        employeeId: input.employeeId,
        validFrom,
        validUntil,
        assignedBy: user.id,
      });
    } catch (error) {
      if (
        error instanceof Error &&
        error.message === "ACTIVE_EMPLOYEE_NOT_FOUND"
      ) {
        throw new ValidationError("Active employee not found");
      }

      if (
        error &&
        typeof error === "object" &&
        "code" in error &&
        error.code === "23P01"
      ) {
        throw new ConflictError(
          "The employee already has an overlapping responsibility period for this storage point",
        );
      }

      throw error;
    }

    await AuditService.log({
      userId: user.id,
      action: "storage_point_responsible:assign",
      entityType: "storage_point_responsible",
      entityId: responsible.id,
      newValues: responsible,
    });

    return responsible;
  },

  async end(responsibleId: string, validUntil?: string) {
    const user = await requireMinRole("admin");

    if (!isUuid(responsibleId)) {
      throw new ValidationError("Invalid responsible assignment ID");
    }

    const endDate = validUntil ?? new Date().toISOString().slice(0, 10);

    if (!isValidDate(endDate)) {
      throw new ValidationError("Invalid end date");
    }

    const existing = await sql`
      SELECT *
      FROM storage_point_responsibles
      WHERE id = ${responsibleId}
      LIMIT 1
    `;

    if (!existing[0]) {
      throw new NotFoundError("Responsible assignment not found");
    }

    const updated = await storagePointResponsiblesRepository.end(
      responsibleId,
      endDate,
    );

    if (!updated) {
      throw new ConflictError(
        "The responsibility period cannot be ended with this date",
      );
    }

    await AuditService.log({
      userId: user.id,
      action: "storage_point_responsible:end",
      entityType: "storage_point_responsible",
      entityId: responsibleId,
      oldValues: existing[0],
      newValues: updated,
    });

    return updated;
  },
};
