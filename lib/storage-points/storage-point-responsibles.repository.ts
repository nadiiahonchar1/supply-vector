import { sql } from "@/db";
import type { StoragePointResponsible } from "@/shared/types";
import type { StoragePointResponsibleDbRow } from "./storage-point-responsibles.types";

function mapResponsible(
  row: StoragePointResponsibleDbRow,
): StoragePointResponsible {
  return {
    ...row,
    created_at:
      row.created_at instanceof Date
        ? row.created_at.toISOString()
        : row.created_at,
  };
}

export const storagePointResponsiblesRepository = {
  async getByStoragePointId(
    storagePointId: string,
    includeHistory = false,
  ): Promise<StoragePointResponsible[]> {
    const rows = includeHistory
      ? ((await sql`
          SELECT
            spr.id,
            spr.storage_point_id,
            spr.employee_id,
            e.first_name,
            e.last_name,
            e.phone,
            e.is_active AS employee_is_active,
            spr.valid_from::text,
            spr.valid_until::text,
            spr.assigned_by,
            spr.created_at
          FROM storage_point_responsibles spr
          JOIN employees e ON e.id = spr.employee_id
          WHERE spr.storage_point_id = ${storagePointId}
          ORDER BY spr.valid_from DESC, e.last_name, e.first_name
        `) as StoragePointResponsibleDbRow[])
      : ((await sql`
          SELECT
            spr.id,
            spr.storage_point_id,
            spr.employee_id,
            e.first_name,
            e.last_name,
            e.phone,
            e.is_active AS employee_is_active,
            spr.valid_from::text,
            spr.valid_until::text,
            spr.assigned_by,
            spr.created_at
          FROM storage_point_responsibles spr
          JOIN employees e ON e.id = spr.employee_id
          WHERE spr.storage_point_id = ${storagePointId}
            AND spr.valid_from <= CURRENT_DATE
            AND (
              spr.valid_until IS NULL
              OR spr.valid_until >= CURRENT_DATE
            )
          ORDER BY e.last_name, e.first_name
        `) as StoragePointResponsibleDbRow[]);

    return rows.map(mapResponsible);
  },

  async assign(input: {
    storagePointId: string;
    employeeId: string;
    validFrom: string;
    validUntil: string | null;
    assignedBy: string;
  }): Promise<StoragePointResponsible> {
    const rows = (await sql`
      INSERT INTO storage_point_responsibles (
        storage_point_id,
        employee_id,
        valid_from,
        valid_until,
        assigned_by
      )
      SELECT
        ${input.storagePointId},
        e.id,
        ${input.validFrom}::date,
        ${input.validUntil}::date,
        ${input.assignedBy}
      FROM employees e
      WHERE e.id = ${input.employeeId}
        AND e.is_active = TRUE
      RETURNING
        id,
        storage_point_id,
        employee_id,
        NULL::text AS first_name,
        NULL::text AS last_name,
        NULL::text AS phone,
        TRUE AS employee_is_active,
        valid_from::text,
        valid_until::text,
        assigned_by,
        created_at
    `) as StoragePointResponsibleDbRow[];

    if (!rows[0]) {
      throw new Error("ACTIVE_EMPLOYEE_NOT_FOUND");
    }

    const employeeRows = (await sql`
      SELECT
        spr.id,
        spr.storage_point_id,
        spr.employee_id,
        e.first_name,
        e.last_name,
        e.phone,
        e.is_active AS employee_is_active,
        spr.valid_from::text,
        spr.valid_until::text,
        spr.assigned_by,
        spr.created_at
      FROM storage_point_responsibles spr
      JOIN employees e ON e.id = spr.employee_id
      WHERE spr.id = ${rows[0].id}
      LIMIT 1
    `) as StoragePointResponsibleDbRow[];

    if (!employeeRows[0]) {
      throw new Error("ASSIGNED_RESPONSIBLE_NOT_FOUND");
    }

    return mapResponsible(employeeRows[0]);
  },

  async end(
    responsibleId: string,
    validUntil: string,
  ): Promise<StoragePointResponsible | null> {
    const rows = (await sql`
      UPDATE storage_point_responsibles spr
      SET valid_until = ${validUntil}::date
      FROM employees e
      WHERE spr.id = ${responsibleId}
        AND e.id = spr.employee_id
        AND spr.valid_from <= ${validUntil}::date
        AND (
          spr.valid_until IS NULL
          OR spr.valid_until > ${validUntil}::date
        )
      RETURNING
        spr.id,
        spr.storage_point_id,
        spr.employee_id,
        e.first_name,
        e.last_name,
        e.phone,
        e.is_active AS employee_is_active,
        spr.valid_from::text,
        spr.valid_until::text,
        spr.assigned_by,
        spr.created_at
    `) as StoragePointResponsibleDbRow[];

    return rows[0] ? mapResponsible(rows[0]) : null;
  },
};
