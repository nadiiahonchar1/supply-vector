import { sql } from "@/db";

import {
  INVENTORY_BLOCK_MOVEMENT_TYPES,
  INVENTORY_BLOCK_REASONS,
  INVENTORY_MOVEMENT_TYPES,
  INVENTORY_RESERVATION_MOVEMENT_TYPES,
} from "@/shared/constants";

import type {
  InventoryAdjustmentInput,
  InventoryBlock,
  InventoryBlockInput,
  InventoryBlockMovement,
  InventoryMovement,
  InventoryOverviewItem,
  InventoryReceiptDetails,
  InventoryReceiptInput,
  InventoryReservationMovement,
  InventoryUnblockInput,
  InventoryOperationConfirmationInput,
} from "@/shared/types";

import type {
  InventoryBlockDbRow,
  InventoryBlockMovementDbRow,
  InventoryMovementDbRow,
  InventoryOverviewDbRow,
  InventoryReceiptDetailsDbRow,
  InventoryReservationMovementDbRow,
} from "./inventory.types";

type Pagination = {
  limit: number;
  offset: number;
};

type ReservationRelease = {
  reservation_id: string;
  quantity: number;
};

function toInteger(value: number | string): number {
  const result = Number(value);

  if (!Number.isSafeInteger(result)) {
    throw new Error("Invalid integer value returned by database");
  }

  return result;
}

function toDecimal(value: number | string): number {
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

function assertEnum<const T extends readonly string[]>(
  value: string,
  allowedValues: T,
  fieldName: string,
): T[number] {
  if (!(allowedValues as readonly string[]).includes(value)) {
    throw new Error(`Invalid ${fieldName} returned by database`);
  }

  return value as T[number];
}

function getFunctionResultId(rows: unknown[], fieldName: string): string {
  const row = rows[0] as Record<string, unknown> | undefined;
  const value = row?.[fieldName];

  if (typeof value !== "string" || value.length === 0) {
    throw new Error(`Database function did not return ${fieldName}`);
  }

  return value;
}

function mapOverviewRow(row: InventoryOverviewDbRow): InventoryOverviewItem {
  return {
    inventory_id: row.inventory_id,
    storage_point_id: row.storage_point_id,
    storage_point_name: row.storage_point_name,
    city: row.city,
    storage_point_status: row.storage_point_status,
    product_id: row.product_id,
    sku: row.sku,
    product_name: row.product_name,
    weight_kg: toDecimal(row.weight_kg),
    volume_m3: toDecimal(row.volume_m3),
    physical_quantity: toInteger(row.physical_quantity),
    reserved_quantity: toInteger(row.reserved_quantity),
    blocked_quantity: toInteger(row.blocked_quantity),
    closure_blocked_quantity: toInteger(row.closure_blocked_quantity),
    calculated_available_quantity: toInteger(row.calculated_available_quantity),
    available_quantity: toInteger(row.available_quantity),
    unadjusted_available_quantity: toInteger(row.unadjusted_available_quantity),
    updated_at: toDateString(row.updated_at),
  };
}

function mapMovementRow(row: InventoryMovementDbRow): InventoryMovement {
  return {
    id: row.id,
    inventory_id: row.inventory_id,
    storage_point_id: row.storage_point_id,
    product_id: row.product_id,
    movement_type: assertEnum(
      row.movement_type,
      Object.values(INVENTORY_MOVEMENT_TYPES),
      "inventory movement type",
    ),
    quantity: toInteger(row.quantity),
    quantity_before: toInteger(row.quantity_before),
    quantity_after: toInteger(row.quantity_after),
    reference_type: row.reference_type,
    reference_id: row.reference_id,
    reason: row.reason,
    accounting_act_number: row.accounting_act_number,
    operation_key: row.operation_key,
    created_by: row.created_by,
    created_at: toDateString(row.created_at),
  };
}

function mapBlockRow(row: InventoryBlockDbRow): InventoryBlock {
  return {
    id: row.id,
    inventory_id: row.inventory_id,
    reason: assertEnum(
      row.reason,
      Object.values(INVENTORY_BLOCK_REASONS),
      "inventory block reason",
    ),
    comment: row.comment,
    initial_quantity: toInteger(row.initial_quantity),
    unblocked_quantity: toInteger(row.unblocked_quantity),
    operation_key: row.operation_key,
    created_by: row.created_by,
    created_at: toDateString(row.created_at),
  };
}

function mapBlockMovementRow(
  row: InventoryBlockMovementDbRow,
): InventoryBlockMovement {
  return {
    id: row.id,
    block_id: row.block_id,
    movement_type: assertEnum(
      row.movement_type,
      Object.values(INVENTORY_BLOCK_MOVEMENT_TYPES),
      "inventory block movement type",
    ),
    quantity: toInteger(row.quantity),
    reference_type: row.reference_type,
    reference_id: row.reference_id,
    reason: row.reason,
    comment: row.comment,
    operation_key: row.operation_key,
    created_by: row.created_by,
    created_at: toDateString(row.created_at),
  };
}

function mapReservationMovementRow(
  row: InventoryReservationMovementDbRow,
): InventoryReservationMovement {
  return {
    id: row.id,
    reservation_id: row.reservation_id,
    movement_type: assertEnum(
      row.movement_type,
      Object.values(INVENTORY_RESERVATION_MOVEMENT_TYPES),
      "inventory reservation movement type",
    ),
    quantity: toInteger(row.quantity),
    reference_type: row.reference_type,
    reference_id: row.reference_id,
    reason: row.reason,
    operation_key: row.operation_key,
    created_by: row.created_by,
    created_at: toDateString(row.created_at),
  };
}

function mapReceiptRows(
  rows: InventoryReceiptDetailsDbRow[],
): InventoryReceiptDetails[] {
  const receipts = new Map<string, InventoryReceiptDetails>();

  for (const row of rows) {
    let receipt = receipts.get(row.receipt_id);

    if (!receipt) {
      receipt = {
        receipt_id: row.receipt_id,
        receipt_number: row.receipt_number,
        storage_point_id: row.storage_point_id,
        storage_point_name: row.storage_point_name,
        created_by: row.created_by,
        received_at: toDateString(row.received_at),
        created_at: toDateString(row.created_at),
        comment: row.comment,
        items: [],
      };

      receipts.set(row.receipt_id, receipt);
    }

    receipt.items.push({
      receipt_item_id: row.receipt_item_id,
      product_id: row.product_id,
      sku: row.sku,
      product_name: row.product_name,
      supplier_name: row.supplier_name,
      quantity: toInteger(row.quantity),
      item_comment: row.item_comment,
    });
  }

  return Array.from(receipts.values());
}

function mapReservationReleases(
  releases: InventoryBlockInput["reservationReleases"],
): ReservationRelease[] {
  return releases.map((release) => ({
    reservation_id: release.reservationId,
    quantity: release.quantity,
  }));
}

export const inventoryRepository = {
  async getOverview(filters?: {
    storagePointId?: string;
    productId?: string;
    pagination?: Pagination;
  }): Promise<InventoryOverviewItem[]> {
    const storagePointId = filters?.storagePointId ?? null;
    const productId = filters?.productId ?? null;
    const limit = filters?.pagination?.limit ?? 100;
    const offset = filters?.pagination?.offset ?? 0;

    const rows = await sql`
      SELECT *
      FROM v_inventory_overview
      WHERE (
        ${storagePointId}::UUID IS NULL
        OR storage_point_id = ${storagePointId}::UUID
      )
      AND (
        ${productId}::UUID IS NULL
        OR product_id = ${productId}::UUID
      )
      ORDER BY storage_point_name, product_name
      LIMIT ${limit}
      OFFSET ${offset}
    `;

    return (rows as unknown as InventoryOverviewDbRow[]).map(mapOverviewRow);
  },

  async getOverviewById(
    inventoryId: string,
  ): Promise<InventoryOverviewItem | null> {
    const rows = await sql`
      SELECT *
      FROM v_inventory_overview
      WHERE inventory_id = ${inventoryId}::UUID
      LIMIT 1
    `;

    const row = (rows as unknown as InventoryOverviewDbRow[])[0];

    return row ? mapOverviewRow(row) : null;
  },

  async getMovements(
    inventoryId: string,
    pagination: Pagination,
  ): Promise<InventoryMovement[]> {
    const rows = await sql`
      SELECT
        id,
        inventory_id,
        storage_point_id,
        product_id,
        movement_type,
        quantity,
        quantity_before,
        quantity_after,
        reference_type,
        reference_id,
        reason,
        accounting_act_number,
        operation_key,
        created_by,
        created_at
      FROM inventory_movements
      WHERE inventory_id = ${inventoryId}::UUID
      ORDER BY created_at DESC, id DESC
      LIMIT ${pagination.limit}
      OFFSET ${pagination.offset}
    `;

    return (rows as unknown as InventoryMovementDbRow[]).map(mapMovementRow);
  },

  async getBlocks(
    inventoryId: string,
    pagination: Pagination,
  ): Promise<InventoryBlock[]> {
    const rows = await sql`
      SELECT
        id,
        inventory_id,
        reason,
        comment,
        initial_quantity,
        unblocked_quantity,
        operation_key,
        created_by,
        created_at
      FROM inventory_blocks
      WHERE inventory_id = ${inventoryId}::UUID
      ORDER BY created_at DESC, id DESC
      LIMIT ${pagination.limit}
      OFFSET ${pagination.offset}
    `;

    return (rows as unknown as InventoryBlockDbRow[]).map(mapBlockRow);
  },

  async getBlockMovements(
    blockId: string,
    pagination: Pagination,
  ): Promise<InventoryBlockMovement[]> {
    const rows = await sql`
      SELECT
        id,
        block_id,
        movement_type,
        quantity,
        reference_type,
        reference_id,
        reason,
        comment,
        operation_key,
        created_by,
        created_at
      FROM inventory_block_movements
      WHERE block_id = ${blockId}::UUID
      ORDER BY created_at DESC, id DESC
      LIMIT ${pagination.limit}
      OFFSET ${pagination.offset}
    `;

    return (rows as unknown as InventoryBlockMovementDbRow[]).map(
      mapBlockMovementRow,
    );
  },

  async getReservationMovements(
    reservationId: string,
    pagination: Pagination,
  ): Promise<InventoryReservationMovement[]> {
    const rows = await sql`
      SELECT
        id,
        reservation_id,
        movement_type,
        quantity,
        reference_type,
        reference_id,
        reason,
        operation_key,
        created_by,
        created_at
      FROM inventory_reservation_movements
      WHERE reservation_id = ${reservationId}::UUID
      ORDER BY created_at DESC, id DESC
      LIMIT ${pagination.limit}
      OFFSET ${pagination.offset}
    `;

    return (rows as unknown as InventoryReservationMovementDbRow[]).map(
      mapReservationMovementRow,
    );
  },

  async getReceipts(
    storagePointId: string,
    pagination: Pagination,
  ): Promise<InventoryReceiptDetails[]> {
    const rows = await sql`
      WITH selected_receipts AS (
        SELECT
          receipt_id,
          MAX(received_at) AS received_at
        FROM v_inventory_receipt_details
        WHERE storage_point_id = ${storagePointId}::UUID
        GROUP BY receipt_id
        ORDER BY received_at DESC
        LIMIT ${pagination.limit}
        OFFSET ${pagination.offset}
      )
      SELECT details.*
      FROM v_inventory_receipt_details details
      INNER JOIN selected_receipts selected
        ON selected.receipt_id = details.receipt_id
      ORDER BY
        selected.received_at DESC,
        details.receipt_id,
        details.product_name
    `;

    return mapReceiptRows(rows as unknown as InventoryReceiptDetailsDbRow[]);
  },

  async getReceiptById(
    receiptId: string,
  ): Promise<InventoryReceiptDetails | null> {
    const rows = await sql`
      SELECT *
      FROM v_inventory_receipt_details
      WHERE receipt_id = ${receiptId}::UUID
      ORDER BY product_name
    `;

    const receipts = mapReceiptRows(
      rows as unknown as InventoryReceiptDetailsDbRow[],
    );

    return receipts[0] ?? null;
  },

  async registerReceipt(
    input: InventoryReceiptInput,
    userId: string,
  ): Promise<string> {
    const items = input.items.map((item) => ({
      product_id: item.productId,
      quantity: item.quantity,
      supplier_name: item.supplierName,
      comment: item.comment ?? null,
    }));

    const rows = await sql`
      SELECT public.register_inventory_receipt(
        ${input.storagePointId}::UUID,
        ${input.receiptNumber},
        ${userId}::UUID,
        ${input.operationKey}::UUID,
        ${JSON.stringify(items)}::JSONB,
        ${input.comment ?? null}
      ) AS receipt_id
    `;

    return getFunctionResultId(rows, "receipt_id");
  },

  async blockInventory(
    input: InventoryBlockInput,
    userId: string,
  ): Promise<string> {
    const reservationReleases = mapReservationReleases(
      input.reservationReleases,
    );

    const rows = await sql`
      SELECT public.block_inventory(
        ${input.inventoryId}::UUID,
        ${input.quantity},
        ${input.reason},
        ${userId}::UUID,
        ${input.operationKey}::UUID,
        ${JSON.stringify(reservationReleases)}::JSONB,
        ${input.comment ?? null}
      ) AS block_id
    `;

    return getFunctionResultId(rows, "block_id");
  },

  async unblockInventory(
    input: InventoryUnblockInput,
    userId: string,
  ): Promise<string> {
    const rows = await sql`
      SELECT public.unblock_inventory(
        ${input.blockId}::UUID,
        ${input.quantity},
        ${input.reason},
        ${userId}::UUID,
        ${input.operationKey}::UUID
      ) AS movement_id
    `;

    return getFunctionResultId(rows, "movement_id");
  },

  async adjustInventory(
    input: InventoryAdjustmentInput,
    userId: string,
  ): Promise<string> {
    const reservationReleases = mapReservationReleases(
      input.reservationReleases,
    );

    const rows = await sql`
      SELECT public.adjust_inventory(
        ${input.inventoryId}::UUID,
        ${input.actualQuantity},
        ${input.reason},
        ${userId}::UUID,
        ${input.operationKey}::UUID,
        ${JSON.stringify(reservationReleases)}::JSONB,
        ${input.accountingActNumber ?? null}
      ) AS movement_id
    `;

    return getFunctionResultId(rows, "movement_id");
  },

  async confirmStoragePointOperation(
    input: InventoryOperationConfirmationInput,
    userId: string,
  ): Promise<string> {
    const employees = await sql`
      SELECT id
      FROM employees
      WHERE user_id = ${userId}::UUID
        AND is_active = TRUE
      LIMIT 1
    `;

    const employee = employees[0] as { id: string } | undefined;

    if (!employee) {
      throw new Error("ACTIVE_EMPLOYEE_REQUIRED");
    }

    const rows = await sql`
      SELECT public.confirm_storage_point_operation(
        ${input.storagePointId}::UUID,
        ${input.operationType},
        ${input.operationKey}::UUID,
        ${employee.id}::UUID,
        ${input.comment ?? null}
      ) AS confirmation_id
    `;

    return getFunctionResultId(rows, "confirmation_id");
  },
};
