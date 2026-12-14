import type {
  InventoryBlockReason,
  InventoryBlockMovementType,
  InventoryMovementType,
  InventoryReservationMovementType,
} from "@/shared/constants";

import type {
  inventoryAdjustmentSchema,
  inventoryBlockSchema,
  inventoryReceiptSchema,
  inventoryUnblockSchema,
  inventoryOperationConfirmationSchema,
} from "@/shared/validation";

import type { z } from "zod";

export type InventoryOverviewItem = {
  inventory_id: string;
  storage_point_id: string;
  storage_point_name: string;
  city: string;
  storage_point_status: "active" | "unavailable" | "closed";
  product_id: string;
  sku: string;
  product_name: string;
  weight_kg: number;
  volume_m3: number;
  physical_quantity: number;
  reserved_quantity: number;
  blocked_quantity: number;
  closure_blocked_quantity: number;
  calculated_available_quantity: number;
  available_quantity: number;
  unadjusted_available_quantity: number;
  updated_at: string;
};

export type InventoryMovement = {
  id: string;
  inventory_id: string;
  storage_point_id: string;
  product_id: string;
  movement_type: InventoryMovementType;
  quantity: number;
  quantity_before: number;
  quantity_after: number;
  reference_type: string | null;
  reference_id: string | null;
  reason: string | null;
  accounting_act_number: string | null;
  operation_key: string | null;
  created_by: string;
  created_at: string;
};

export type InventoryBlock = {
  id: string;
  inventory_id: string;
  reason: InventoryBlockReason;
  comment: string | null;
  initial_quantity: number;
  unblocked_quantity: number;
  operation_key: string | null;
  created_by: string;
  created_at: string;
};

export type InventoryBlockMovement = {
  id: string;
  block_id: string;
  movement_type: InventoryBlockMovementType;
  quantity: number;
  reference_type: string | null;
  reference_id: string | null;
  reason: string | null;
  comment: string | null;
  operation_key: string | null;
  created_by: string;
  created_at: string;
};

export type InventoryReservationMovement = {
  id: string;
  reservation_id: string;
  movement_type: InventoryReservationMovementType;
  quantity: number;
  reference_type: string | null;
  reference_id: string | null;
  reason: string | null;
  operation_key: string | null;
  created_by: string;
  created_at: string;
};

export type InventoryReceiptItem = {
  receipt_item_id: string;
  product_id: string;
  sku: string;
  product_name: string;
  supplier_name: string;
  quantity: number;
  item_comment: string | null;
};

export type InventoryReceiptDetails = {
  receipt_id: string;
  receipt_number: string;
  storage_point_id: string;
  storage_point_name: string;
  created_by: string;
  received_at: string;
  created_at: string;
  comment: string | null;
  items: InventoryReceiptItem[];
};

export type InventoryReceiptInput = z.infer<typeof inventoryReceiptSchema>;

export type InventoryBlockInput = z.infer<typeof inventoryBlockSchema>;

export type InventoryUnblockInput = z.infer<typeof inventoryUnblockSchema>;

export type InventoryAdjustmentInput = z.infer<
  typeof inventoryAdjustmentSchema
>;

export type InventoryReservationReleaseInput = {
  reservationId: string;
  quantity: number;
};

export type InventoryOperationConfirmationInput = z.infer<
  typeof inventoryOperationConfirmationSchema
>;