import { sql } from "@/db";

import type {
  StoragePoint,
  StoragePointCreateInput,
  StoragePointUpdateInput,
} from "@/shared/types";
import type { StoragePointStatus } from "@/shared/constants";
import type { StoragePointDbRow } from "./storage-points.types";

type Pagination = {
  limit: number;
  offset: number;
};

type StoragePointFilters = {
  status?: StoragePointStatus;
  city?: string;
  search?: string;
  pagination: Pagination;
};

function toDecimal(value: number | string | null): number | null {
  if (value === null) {
    return null;
  }

  const result = Number(value);

  if (!Number.isFinite(result)) {
    throw new Error("Invalid decimal value returned by database");
  }

  return result;
}

function toDateString(value: string | Date): string {
  const date = value instanceof Date ? value : new Date(value);

  if (Number.isNaN(date.getTime())) {
    throw new Error("Invalid timestamp returned by database");
  }

  return date.toISOString();
}

function mapStoragePoint(row: StoragePointDbRow): StoragePoint {
  return {
    id: row.id,
    name: row.name,
    city: row.city,
    address: row.address,
    latitude: toDecimal(row.latitude),
    longitude: toDecimal(row.longitude),
    status: row.status as StoragePointStatus,
    created_by: row.created_by,
    updated_by: row.updated_by,
    created_at: toDateString(row.created_at),
    updated_at: toDateString(row.updated_at),
  };
}

export const storagePointsRepository = {
  async getAll(filters: StoragePointFilters): Promise<StoragePoint[]> {
    const { status, city, search, pagination } = filters;

    const rows = await sql`
      SELECT
        id,
        name,
        city,
        address,
        latitude,
        longitude,
        status,
        created_by,
        updated_by,
        created_at,
        updated_at
      FROM storage_points
      WHERE (
        ${status ?? null}::TEXT IS NULL
        OR status = ${status ?? null}
      )
      AND (
        ${city ?? null}::TEXT IS NULL
        OR city ILIKE ${city ? `%${city}%` : null}
      )
      AND (
        ${search ?? null}::TEXT IS NULL
        OR name ILIKE ${search ? `%${search}%` : null}
        OR city ILIKE ${search ? `%${search}%` : null}
        OR address ILIKE ${search ? `%${search}%` : null}
      )
      ORDER BY city, name, id
      LIMIT ${pagination.limit}
      OFFSET ${pagination.offset}
    `;

    return (rows as unknown as StoragePointDbRow[]).map(mapStoragePoint);
  },

  async getById(id: string): Promise<StoragePoint | null> {
    const rows = await sql`
      SELECT
        id,
        name,
        city,
        address,
        latitude,
        longitude,
        status,
        created_by,
        updated_by,
        created_at,
        updated_at
      FROM storage_points
      WHERE id = ${id}::UUID
      LIMIT 1
    `;

    const row = (rows as unknown as StoragePointDbRow[])[0];

    return row ? mapStoragePoint(row) : null;
  },

  async create(
    input: StoragePointCreateInput,
    userId: string,
  ): Promise<StoragePoint> {
    const rows = await sql`
      INSERT INTO storage_points (
        name,
        city,
        address,
        latitude,
        longitude,
        created_by,
        updated_by
      )
      VALUES (
        ${input.name},
        ${input.city},
        ${input.address},
        ${input.latitude ?? null},
        ${input.longitude ?? null},
        ${userId}::UUID,
        ${userId}::UUID
      )
      RETURNING
        id,
        name,
        city,
        address,
        latitude,
        longitude,
        status,
        created_by,
        updated_by,
        created_at,
        updated_at
    `;

    const row = (rows as unknown as StoragePointDbRow[])[0];

    if (!row) {
      throw new Error("Storage point was not returned after creation");
    }

    return mapStoragePoint(row);
  },

  async update(
    id: string,
    input: StoragePointUpdateInput,
    userId: string,
  ): Promise<StoragePoint | null> {
    const rows = await sql`
      UPDATE storage_points
      SET
        name = COALESCE(${input.name ?? null}, name),
        city = COALESCE(${input.city ?? null}, city),
        address = COALESCE(${input.address ?? null}, address),
        latitude = CASE
          WHEN ${input.latitude !== undefined}
            THEN ${input.latitude ?? null}
          ELSE latitude
        END,
        longitude = CASE
          WHEN ${input.longitude !== undefined}
            THEN ${input.longitude ?? null}
          ELSE longitude
        END,
        updated_by = ${userId}::UUID,
        updated_at = NOW()
      WHERE id = ${id}::UUID
      RETURNING
        id,
        name,
        city,
        address,
        latitude,
        longitude,
        status,
        created_by,
        updated_by,
        created_at,
        updated_at
    `;

    const row = (rows as unknown as StoragePointDbRow[])[0];

    return row ? mapStoragePoint(row) : null;
  },
};
