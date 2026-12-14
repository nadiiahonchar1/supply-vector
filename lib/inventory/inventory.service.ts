import { AuditService } from "@/lib/audit/audit.service";
import { requireUser } from "@/lib/auth/permissions";
import { ConflictError, NotFoundError, ValidationError } from "@/lib/errors";
import { validate } from "@/lib/validation";

import {
  inventoryAdjustmentSchema,
  inventoryBlockSchema,
  inventoryOperationConfirmationSchema,
  inventoryReceiptSchema,
  inventoryUnblockSchema,
} from "@/shared/validation";

import type {
  InventoryAdjustmentInput,
  InventoryBlockInput,
  InventoryOperationConfirmationInput,
  InventoryReceiptInput,
  InventoryUnblockInput,
} from "@/shared/types";

import { inventoryRepository } from "./inventory.repository";

type PaginationInput = {
  limit?: number;
  offset?: number;
};

type OverviewFilters = {
  storagePointId?: string;
  productId?: string;
  pagination?: PaginationInput;
};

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

function getDatabaseErrorMessage(error: unknown): string {
  if (error instanceof Error) {
    return error.message;
  }

  return String(error);
}

function mapInventoryError(error: unknown): never {
  const message = getDatabaseErrorMessage(error);

  if (
    message.includes("INVENTORY_RECORD_NOT_FOUND") ||
    message.includes("INVENTORY_BLOCK_NOT_FOUND") ||
    message.includes("STORAGE_POINT_NOT_FOUND") ||
    message.includes("PRODUCT_NOT_FOUND")
  ) {
    throw new NotFoundError("Inventory resource not found");
  }

  if (
    message.includes("IDEMPOTENCY_KEY_REUSED") ||
    message.includes("STORAGE_POINT_CLOSED") ||
    message.includes(
      "ACTIVE_STORAGE_POINT_RESPONSIBLE_CONFIRMATION_REQUIRED",
    ) ||
    message.includes("ACTIVE_STORAGE_POINT_RESPONSIBLE_REQUIRED") ||
    message.includes("CONFIRMATION_REQUIRES_UNAVAILABLE_STORAGE_POINT") ||
    message.includes("DUPLICATE_RECEIPT_PRODUCT") ||
    message.includes("uq_inventory_receipts")
  ) {
    throw new ConflictError("Inventory operation cannot be completed");
  }

  if (
    message.includes("INVALID_") ||
    message.includes("_REQUIRED") ||
    message.includes("_TOO_LONG")
  ) {
    throw new ValidationError("Invalid inventory operation");
  }

  throw error;
}

async function executeInventoryOperation<T>(
  operation: () => Promise<T>,
): Promise<T> {
  try {
    return await operation();
  } catch (error) {
    mapInventoryError(error);
  }
}

export const inventoryService = {
  async getOverview(filters?: OverviewFilters) {
    await requireUser();

    if (
      filters?.storagePointId &&
      !/^[0-9a-f-]{36}$/i.test(filters.storagePointId)
    ) {
      throw new ValidationError("Invalid storage point ID");
    }

    if (filters?.productId && !/^[0-9a-f-]{36}$/i.test(filters.productId)) {
      throw new ValidationError("Invalid product ID");
    }

    const pagination = getPagination(filters?.pagination);

    return inventoryRepository.getOverview({
      storagePointId: filters?.storagePointId,
      productId: filters?.productId,
      pagination,
    });
  },

  async getOverviewById(inventoryId: string) {
    await requireUser();

    const inventory = await inventoryRepository.getOverviewById(inventoryId);

    if (!inventory) {
      throw new NotFoundError("Inventory record not found");
    }

    return inventory;
  },

  async getMovements(inventoryId: string, paginationInput?: PaginationInput) {
    await requireUser();

    return inventoryRepository.getMovements(
      inventoryId,
      getPagination(paginationInput),
    );
  },

  async getBlocks(inventoryId: string, paginationInput?: PaginationInput) {
    await requireUser();

    return inventoryRepository.getBlocks(
      inventoryId,
      getPagination(paginationInput),
    );
  },

  async getBlockMovements(blockId: string, paginationInput?: PaginationInput) {
    await requireUser();

    return inventoryRepository.getBlockMovements(
      blockId,
      getPagination(paginationInput),
    );
  },

  async getReservationMovements(
    reservationId: string,
    paginationInput?: PaginationInput,
  ) {
    await requireUser();

    return inventoryRepository.getReservationMovements(
      reservationId,
      getPagination(paginationInput),
    );
  },

  async getReceipts(storagePointId: string, paginationInput?: PaginationInput) {
    await requireUser();

    return inventoryRepository.getReceipts(
      storagePointId,
      getPagination(paginationInput),
    );
  },

  async getReceiptById(receiptId: string) {
    await requireUser();

    const receipt = await inventoryRepository.getReceiptById(receiptId);

    if (!receipt) {
      throw new NotFoundError("Inventory receipt not found");
    }

    return receipt;
  },

  async confirmOperation(rawInput: InventoryOperationConfirmationInput) {
    const user = await requireUser();

    const input = validate(inventoryOperationConfirmationSchema, rawInput);

    return executeInventoryOperation(async () => {
      const confirmationId =
        await inventoryRepository.confirmStoragePointOperation(input, user.id);

      await AuditService.log({
        userId: user.id,
        action: "inventory:confirm",
        entityType: "storage_point_operation_confirmation",
        entityId: confirmationId,
        metadata: {
          storagePointId: input.storagePointId,
          operationType: input.operationType,
          operationKey: input.operationKey,
        },
      });

      return confirmationId;
    });
  },

  async registerReceipt(rawInput: InventoryReceiptInput) {
    const user = await requireUser();

    const input = validate(inventoryReceiptSchema, rawInput);

    return executeInventoryOperation(async () => {
      const receiptId = await inventoryRepository.registerReceipt(
        input,
        user.id,
      );

      await AuditService.log({
        userId: user.id,
        action: "inventory:receipt",
        entityType: "inventory_receipt",
        entityId: receiptId,
        newValues: {
          storagePointId: input.storagePointId,
          receiptNumber: input.receiptNumber,
          items: input.items,
        },
      });

      return receiptId;
    });
  },

  async blockInventory(rawInput: InventoryBlockInput) {
    const user = await requireUser();

    const input = validate(inventoryBlockSchema, rawInput);

    return executeInventoryOperation(async () => {
      const blockId = await inventoryRepository.blockInventory(input, user.id);

      await AuditService.log({
        userId: user.id,
        action: "inventory:block",
        entityType: "inventory_block",
        entityId: blockId,
        newValues: {
          inventoryId: input.inventoryId,
          quantity: input.quantity,
          reason: input.reason,
          comment: input.comment ?? null,
        },
      });

      return blockId;
    });
  },

  async unblockInventory(rawInput: InventoryUnblockInput) {
    const user = await requireUser();

    const input = validate(inventoryUnblockSchema, rawInput);

    return executeInventoryOperation(async () => {
      const movementId = await inventoryRepository.unblockInventory(
        input,
        user.id,
      );

      await AuditService.log({
        userId: user.id,
        action: "inventory:unblock",
        entityType: "inventory_block_movement",
        entityId: movementId,
        newValues: {
          blockId: input.blockId,
          quantity: input.quantity,
          reason: input.reason,
        },
      });

      return movementId;
    });
  },

  async adjustInventory(rawInput: InventoryAdjustmentInput) {
    const user = await requireUser();

    const input = validate(inventoryAdjustmentSchema, rawInput);

    return executeInventoryOperation(async () => {
      const movementId = await inventoryRepository.adjustInventory(
        input,
        user.id,
      );

      await AuditService.log({
        userId: user.id,
        action: "inventory:adjust",
        entityType: "inventory_movement",
        entityId: movementId,
        newValues: {
          inventoryId: input.inventoryId,
          actualQuantity: input.actualQuantity,
          reason: input.reason,
          accountingActNumber: input.accountingActNumber ?? null,
        },
      });

      return movementId;
    });
  },
};
