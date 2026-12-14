import { z } from "zod";

import {
  INVENTORY_BLOCK_REASONS,
  INVENTORY_LIMITS,
} from "@/shared/constants/inventory";

const uuidSchema = z.string().uuid();

const quantitySchema = z
  .number()
  .int()
  .positive()
  .max(INVENTORY_LIMITS.MAX_QUANTITY);

const commentSchema = z
  .string()
  .trim()
  .max(INVENTORY_LIMITS.MAX_COMMENT_LENGTH)
  .optional();

const reservationReleaseSchema = z.object({
  reservationId: uuidSchema,
  quantity: quantitySchema,
});

const reservationReleasesSchema = z
  .array(reservationReleaseSchema)
  .default([])
  .refine(
    (releases) => {
      const ids = releases.map((release) => release.reservationId);
      return new Set(ids).size === ids.length;
    },
    {
      message: "Duplicate reservation IDs are not allowed.",
    },
  );

// -----------------------------------------------------
// INVENTORY RECEIPT
// -----------------------------------------------------

const inventoryReceiptItemSchema = z.object({
  productId: uuidSchema,

  quantity: quantitySchema,

  supplierName: z
    .string()
    .trim()
    .min(1)
    .max(INVENTORY_LIMITS.MAX_SUPPLIER_NAME_LENGTH),

  comment: commentSchema,
});

export const inventoryReceiptSchema = z.object({
  storagePointId: uuidSchema,

  receiptNumber: z
    .string()
    .trim()
    .min(1)
    .max(INVENTORY_LIMITS.MAX_RECEIPT_NUMBER_LENGTH),

  operationKey: uuidSchema,

  comment: commentSchema,

  items: z
    .array(inventoryReceiptItemSchema)
    .min(1)
    .refine(
      (items) => {
        const ids = items.map((item) => item.productId);
        return new Set(ids).size === ids.length;
      },
      {
        message: "A product can only appear once in a receipt.",
      },
    ),
});

// -----------------------------------------------------
// INVENTORY BLOCK
// -----------------------------------------------------

export const inventoryBlockSchema = z
  .object({
    inventoryId: uuidSchema,

    quantity: quantitySchema,

    reason: z.enum([
      INVENTORY_BLOCK_REASONS.DAMAGE,
      INVENTORY_BLOCK_REASONS.SUSPECTED_DAMAGE,
      INVENTORY_BLOCK_REASONS.LOSS,
      INVENTORY_BLOCK_REASONS.OTHER,
    ]),

    comment: commentSchema,

    operationKey: uuidSchema,

    reservationReleases: reservationReleasesSchema,
  })
  .refine(
    (input) =>
      input.reason !== INVENTORY_BLOCK_REASONS.OTHER ||
      Boolean(input.comment?.trim()),
    {
      message: "A comment is required when the reason is 'other'.",
      path: ["comment"],
    },
  );

// -----------------------------------------------------
// INVENTORY UNBLOCK
// -----------------------------------------------------

export const inventoryUnblockSchema = z.object({
  blockId: uuidSchema,

  quantity: quantitySchema,

  reason: z.string().trim().min(1).max(INVENTORY_LIMITS.MAX_COMMENT_LENGTH),

  operationKey: uuidSchema,
});

// -----------------------------------------------------
// INVENTORY ADJUSTMENT
// -----------------------------------------------------

export const inventoryAdjustmentSchema = z.object({
  inventoryId: uuidSchema,

  actualQuantity: z.number().int().min(0).max(INVENTORY_LIMITS.MAX_QUANTITY),

  reason: z.string().trim().min(1).max(INVENTORY_LIMITS.MAX_COMMENT_LENGTH),

  operationKey: uuidSchema,

  reservationReleases: reservationReleasesSchema,

  accountingActNumber: z
    .string()
    .trim()
    .min(1)
    .max(INVENTORY_LIMITS.MAX_RECEIPT_NUMBER_LENGTH)
    .optional(),
});

export const inventoryOperationConfirmationSchema = z.object({
  storagePointId: uuidSchema,

  operationType: z.enum([
    "inventory_block",
    "inventory_unblock",
    "inventory_adjustment",
    "inventory_receipt",
  ]),

  operationKey: uuidSchema,

  comment: commentSchema,
});