import { z } from "zod";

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

const uuidSchema = z.string().uuid();

const NOT_FOUND_ERRORS = new Set([
  "INVENTORY_RECORD_NOT_FOUND",
  "INVENTORY_BLOCK_NOT_FOUND",
  "STORAGE_POINT_NOT_FOUND",
  "PRODUCT_NOT_FOUND",
  "TRANSFER_REQUEST_NOT_FOUND",
  "TRANSFER_REQUEST_ITEM_NOT_FOUND",
  "TRANSFER_REQUEST_SOURCE_NOT_FOUND",
]);

const CONFLICT_ERRORS = new Set([
  "IDEMPOTENCY_KEY_REUSED",
  "STORAGE_POINT_CLOSED",
  "STORAGE_POINT_ALREADY_CLOSED",
  "ACTIVE_CLOSURE_CYCLE_ALREADY_EXISTS",
  "PREVIOUS_CLOSURE_BLOCKS_REMAIN_UNRELEASED",
  "CONFIRMATION_REQUIRES_UNAVAILABLE_STORAGE_POINT",
  "ACTIVE_STORAGE_POINT_RESPONSIBLE_REQUIRED",
  "ACTIVE_STORAGE_POINT_RESPONSIBLE_CONFIRMATION_REQUIRED",
  "ACTIVE_EMPLOYEE_REQUIRED",
  "ACTIVE_USER_REQUIRED",
  "ACTOR_REQUIRED",
  "INSUFFICIENT_AVAILABLE_INVENTORY",
  "RESERVATION_RELEASE_AMOUNT_MISMATCH",
  "UNBLOCK_EXCEEDS_REMAINING_BLOCK",
  "INVENTORY_BLOCKED_BALANCE_MISMATCH",
  "INVENTORY_ADJUSTMENT_NOT_REQUIRED",
  "ACTUAL_QUANTITY_BELOW_BLOCKED_QUANTITY",
  "ACTUAL_QUANTITY_BELOW_COMMITTED_QUANTITY",
  "UNEXPECTED_RESERVATION_RELEASES",
  "ACCOUNTING_ACT_NOT_ALLOWED",
  "DUPLICATE_RECEIPT_PRODUCT",
  "INVENTORY_QUANTITY_OVERFLOW",
  "RESERVATION_INVENTORY_CANNOT_CHANGE",
  "RESERVATION_NOT_ALLOWED_FOR_CLOSED_STORAGE_POINT",
  "ONLY_RESERVATION_RELEASE_ALLOWED_FOR_CLOSED_STORAGE_POINT",
  "INSUFFICIENT_EFFECTIVE_INVENTORY_FOR_RESERVATION",
]);

const VALIDATION_ERRORS = new Set([
  "INVALID_QUANTITY",
  "INVALID_RESERVATION_RELEASE_LIST",
  "INVALID_RESERVATION_RELEASE_ENTRY",
  "DUPLICATE_RESERVATION_RELEASE",
  "INVALID_INVENTORY_BLOCK_REASON",
  "INVENTORY_BLOCK_COMMENT_REQUIRED",
  "INVENTORY_BLOCK_COMMENT_TOO_LONG",
  "UNBLOCK_REASON_REQUIRED",
  "INVALID_ACTUAL_INVENTORY_QUANTITY",
  "INVENTORY_ADJUSTMENT_REASON_REQUIRED",
  "ACCOUNTING_ACT_NUMBER_REQUIRED",
  "INVALID_INITIAL_BLOCK_QUANTITY",
  "INVALID_INITIAL_UNBLOCKED_QUANTITY",
  "INVALID_INVENTORY_BLOCK_RELEASE_QUANTITY",
  "INVALID_INVENTORY_BLOCK_MOVEMENT_QUANTITY",
  "INVENTORY_BLOCK_MOVEMENT_REASON_REQUIRED",
  "INVALID_INVENTORY_BLOCK_MOVEMENT_TYPE",
  "INVALID_INVENTORY_BLOCK_MOVEMENT_REFERENCE",
  "INVALID_RECEIPT_ITEMS",
  "INVALID_RECEIPT_ITEM",
  "RECEIPT_SUPPLIER_REQUIRED",
  "RECEIPT_SUPPLIER_NAME_TOO_LONG",
  "INVALID_RECEIPT_ITEM_COMMENT",
  "RECEIPT_ITEM_COMMENT_TOO_LONG",
  "INVALID_RECEIPT_ARGUMENTS",
  "INVALID_RECEIPT_NUMBER",
  "RECEIPT_COMMENT_TOO_LONG",
  "INVALID_STORAGE_POINT_CONFIRMATION_ARGUMENTS",
  "INVALID_CONFIRMATION_COMMENT",
  "UNSUPPORTED_PHYSICAL_OPERATION_TYPE",
]);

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

function validateId(value: string, fieldName: string): string {
  try {
    return validate(uuidSchema, value);
  } catch {
    throw new ValidationError(`Invalid ${fieldName}`);
  }
}

function getDatabaseErrorMessage(error: unknown): string {
  if (error instanceof Error) {
    return error.message;
  }

  return String(error);
}

function getDatabaseErrorCode(error: unknown): string | null {
  const message = getDatabaseErrorMessage(error);

  // PostgreSQL functions raise domain-specific exception messages.
  // Match only standalone uppercase error identifiers.
  const match = message.match(/\b[A-Z][A-Z0-9_]{2,}\b/);

  return match?.[0] ?? null;
}

function mapInventoryError(error: unknown): never {
  const code = getDatabaseErrorCode(error);

  if (code && NOT_FOUND_ERRORS.has(code)) {
    throw new NotFoundError("Inventory resource not found");
  }

  if (code && CONFLICT_ERRORS.has(code)) {
    throw new ConflictError("Inventory operation cannot be completed");
  }

  if (
    code &&
    (VALIDATION_ERRORS.has(code) ||
      code.startsWith("INVALID_") ||
      code.endsWith("_REQUIRED") ||
      code.endsWith("_TOO_LONG"))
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
  // ---------------------------------------------------
  // INVENTORY OVERVIEW
  // ---------------------------------------------------

  async getOverview(filters?: OverviewFilters) {
    await requireUser();

    const storagePointId = filters?.storagePointId
      ? validateId(filters.storagePointId, "storage point ID")
      : undefined;

    const productId = filters?.productId
      ? validateId(filters.productId, "product ID")
      : undefined;

    const pagination = getPagination(filters?.pagination);

    return inventoryRepository.getOverview({
      storagePointId,
      productId,
      pagination,
    });
  },

  async getOverviewById(inventoryId: string) {
    await requireUser();

    const id = validateId(inventoryId, "inventory ID");

    const inventory = await inventoryRepository.getOverviewById(id);

    if (!inventory) {
      throw new NotFoundError("Inventory record not found");
    }

    return inventory;
  },

  // ---------------------------------------------------
  // INVENTORY MOVEMENTS
  // ---------------------------------------------------

  async getMovements(inventoryId: string, paginationInput?: PaginationInput) {
    await requireUser();

    const id = validateId(inventoryId, "inventory ID");

    return inventoryRepository.getMovements(id, getPagination(paginationInput));
  },

  // ---------------------------------------------------
  // INVENTORY BLOCKS
  // ---------------------------------------------------

  async getBlocks(inventoryId: string, paginationInput?: PaginationInput) {
    await requireUser();

    const id = validateId(inventoryId, "inventory ID");

    return inventoryRepository.getBlocks(id, getPagination(paginationInput));
  },

  async getBlockMovements(blockId: string, paginationInput?: PaginationInput) {
    await requireUser();

    const id = validateId(blockId, "block ID");

    return inventoryRepository.getBlockMovements(
      id,
      getPagination(paginationInput),
    );
  },

  // ---------------------------------------------------
  // RESERVATION MOVEMENTS
  // ---------------------------------------------------

  async getReservationMovements(
    reservationId: string,
    paginationInput?: PaginationInput,
  ) {
    await requireUser();

    const id = validateId(reservationId, "reservation ID");

    return inventoryRepository.getReservationMovements(
      id,
      getPagination(paginationInput),
    );
  },

  // ---------------------------------------------------
  // INVENTORY RECEIPTS
  // ---------------------------------------------------

  async getReceipts(storagePointId: string, paginationInput?: PaginationInput) {
    await requireUser();

    const id = validateId(storagePointId, "storage point ID");

    return inventoryRepository.getReceipts(id, getPagination(paginationInput));
  },

  async getReceiptById(receiptId: string) {
    await requireUser();

    const id = validateId(receiptId, "receipt ID");

    const receipt = await inventoryRepository.getReceiptById(id);

    if (!receipt) {
      throw new NotFoundError("Inventory receipt not found");
    }

    return receipt;
  },

  // ---------------------------------------------------
  // STORAGE POINT OPERATION CONFIRMATION
  // ---------------------------------------------------

  async confirmOperation(rawInput: InventoryOperationConfirmationInput) {
    const user = await requireUser();

    const input = validate(inventoryOperationConfirmationSchema, rawInput);

    const confirmationId = await executeInventoryOperation(() =>
      inventoryRepository.confirmStoragePointOperation(input, user.id),
    );

    // Keep audit outside the database error mapper.
    // If audit fails, the caller can safely retry with the same key.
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
  },

  // ---------------------------------------------------
  // REGISTER INVENTORY RECEIPT
  // ---------------------------------------------------

  async registerReceipt(rawInput: InventoryReceiptInput) {
    const user = await requireUser();

    const input = validate(inventoryReceiptSchema, rawInput);

    const receiptId = await executeInventoryOperation(() =>
      inventoryRepository.registerReceipt(input, user.id),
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
  },

  // ---------------------------------------------------
  // BLOCK INVENTORY
  // ---------------------------------------------------

  async blockInventory(rawInput: InventoryBlockInput) {
    const user = await requireUser();

    const input = validate(inventoryBlockSchema, rawInput);

    const blockId = await executeInventoryOperation(() =>
      inventoryRepository.blockInventory(input, user.id),
    );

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
        reservationReleases: input.reservationReleases,
      },
    });

    return blockId;
  },

  // ---------------------------------------------------
  // UNBLOCK INVENTORY
  // ---------------------------------------------------

  async unblockInventory(rawInput: InventoryUnblockInput) {
    const user = await requireUser();

    const input = validate(inventoryUnblockSchema, rawInput);

    const movementId = await executeInventoryOperation(() =>
      inventoryRepository.unblockInventory(input, user.id),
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
  },

  // ---------------------------------------------------
  // INVENTORY ADJUSTMENT
  // ---------------------------------------------------

  async adjustInventory(rawInput: InventoryAdjustmentInput) {
    const user = await requireUser();

    const input = validate(inventoryAdjustmentSchema, rawInput);

    const movementId = await executeInventoryOperation(() =>
      inventoryRepository.adjustInventory(input, user.id),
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
        reservationReleases: input.reservationReleases,
      },
    });

    return movementId;
  },
};
