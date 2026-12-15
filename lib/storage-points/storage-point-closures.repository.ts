import { sql } from "@/db";
import type {
  StoragePointClosureBlockRow,
  StoragePointClosureCycleRow,
  StoragePointClosureInspectionRow,
} from "./storage-point-closures.types";

export const storagePointClosuresRepository = {
  async getCycles(
    storagePointId: string,
  ): Promise<StoragePointClosureCycleRow[]> {
    const rows = (await sql`
      SELECT
        id,
        storage_point_id,
        closed_at,
        closed_by,
        reopened_at,
        reopened_by,
        closure_reason,
        reopening_reason,
        created_at
      FROM storage_point_closure_cycles
      WHERE storage_point_id = ${storagePointId}
      ORDER BY closed_at DESC, id DESC
    `) as StoragePointClosureCycleRow[];

    return rows;
  },

  async getCycleById(
    storagePointId: string,
    cycleId: string,
  ): Promise<StoragePointClosureCycleRow | null> {
    const rows = (await sql`
      SELECT
        id,
        storage_point_id,
        closed_at,
        closed_by,
        reopened_at,
        reopened_by,
        closure_reason,
        reopening_reason,
        created_at
      FROM storage_point_closure_cycles
      WHERE storage_point_id = ${storagePointId}
        AND id = ${cycleId}
      LIMIT 1
    `) as StoragePointClosureCycleRow[];

    return rows[0] ?? null;
  },

  async getBlocks(
    storagePointId: string,
    cycleId: string,
  ): Promise<StoragePointClosureBlockRow[]> {
    const rows = (await sql`
      SELECT
        s.closure_block_id,
        s.closure_cycle_id,
        s.storage_point_id,
        s.storage_point_name,
        s.inventory_id,
        s.product_id,
        s.sku,
        s.product_name,
        s.initial_quantity,
        s.released_quantity,
        s.remaining_blocked_quantity,
        s.inspected_quantity,
        s.suitable_quantity,
        s.unsuitable_quantity,
        s.uninspected_quantity,
        s.reopened_at,
        s.inspection_status,
        c.closed_at
      FROM v_storage_point_closure_inspection_status s
      JOIN storage_point_closure_cycles c
        ON c.id = s.closure_cycle_id
      WHERE s.storage_point_id = ${storagePointId}
        AND s.closure_cycle_id = ${cycleId}
      ORDER BY s.product_name, s.sku, s.closure_block_id
    `) as StoragePointClosureBlockRow[];

    return rows;
  },

  async getBlockById(
    storagePointId: string,
    blockId: string,
  ): Promise<{ id: string; closure_cycle_id: string } | null> {
    const rows = (await sql`
      SELECT
        id,
        closure_cycle_id
      FROM storage_point_closure_blocks
      WHERE id = ${blockId}
        AND storage_point_id = ${storagePointId}
      LIMIT 1
    `) as { id: string; closure_cycle_id: string }[];

    return rows[0] ?? null;
  },

  async getInspections(
    blockId: string,
  ): Promise<StoragePointClosureInspectionRow[]> {
    const rows = (await sql`
      SELECT
        i.id,
        i.closure_block_id,
        i.closure_cycle_id,
        i.inspected_quantity,
        i.suitable_quantity,
        i.unsuitable_quantity,
        i.inspected_by,
        e.first_name AS inspector_first_name,
        e.last_name AS inspector_last_name,
        i.comment,
        i.inspected_at
      FROM storage_point_closure_inspections i
      JOIN employees e
        ON e.id = i.inspected_by
      WHERE i.closure_block_id = ${blockId}
      ORDER BY i.inspected_at DESC, i.id DESC
    `) as StoragePointClosureInspectionRow[];

    return rows;
  },
};
