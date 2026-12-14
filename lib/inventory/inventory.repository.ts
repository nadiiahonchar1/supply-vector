import { sql } from "@/db";

import type {
  InventoryAdjustmentInput,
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

function toNumber(value: number | string): number {
  const result = Number(value);

  if (!Number.isSafeInteger(result) && !Number.isFinite(result)) {
    throw new Error("Invalid numeric value returned by database");
  }

  return result;
}

function toDateString(value: string | Date): string {
  return value instanceof Date ? value.toISOString() : value;
}

function mapOverviewRow(row: InventoryOverviewDbRow): InventoryOverviewItem {
  return {
    ...row,
    weight_kg: Number(row.weight_kg),
    volume_m3: Number(row.volume_m3),
    calculated_available_quantity: toNumber(row.calculated_available_quantity),
    available_quantity: toNumber(row.available_quantity),
    unadjusted_available_quantity: toNumber(row.unadjusted_available_quantity),
    updated_at: toDateString(row.updated_at),
  };
}

function mapMovementRow(row: InventoryMovementDbRow): InventoryMovement {
  return {
    ...row,
    created_at: toDateString(row.created_at),
  } as InventoryMovement;
}

function mapBlockMovementRow(
  row: InventoryBlockMovementDbRow,
): InventoryBlockMovement {
  return {
    ...row,
    created_at: toDateString(row.created_at),
  } as InventoryBlockMovement;
}

function mapReservationMovementRow(
  row: InventoryReservationMovementDbRow,
): InventoryReservationMovement {
  return {
    ...row,
    created_at: toDateString(row.created_at),
  } as InventoryReservationMovement;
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
      quantity: row.quantity,
      item_comment: row.item_comment,
    });
  }

  return Array.from(receipts.values());
}

function mapReservationReleases(
  releases: InventoryBlockInput["reservationReleases"],
): Array<{ reservation_id: string; quantity: number }> {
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

  async getBlocks(inventoryId: string, pagination: Pagination) {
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

    return (rows as unknown as InventoryBlockDbRow[]).map((row) => ({
      ...row,
      created_at: toDateString(row.created_at),
    }));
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

    return (rows[0] as { receipt_id: string }).receipt_id;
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

    return (rows[0] as { block_id: string }).block_id;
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

    return (rows[0] as { movement_id: string }).movement_id;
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

    return (rows[0] as { movement_id: string }).movement_id;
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

    return (rows[0] as { confirmation_id: string }).confirmation_id;
  },
};
