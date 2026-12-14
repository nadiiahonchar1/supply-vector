export const INVENTORY_MOVEMENT_TYPES = {
  RECEIPT: "receipt",
  SHIPMENT_LOAD: "shipment_load",
  SHIPMENT_UNLOAD: "shipment_unload",
  SHIPMENT_RECEIVE: "shipment_receive",
  SHIPMENT_RETURN: "shipment_return",
  SALVAGE_RETURN: "salvage_return",
  WRITEOFF: "writeoff",
  ADJUSTMENT: "adjustment",
} as const;

export const INVENTORY_BLOCK_REASONS = {
  DAMAGE: "damage",
  SUSPECTED_DAMAGE: "suspected_damage",
  LOSS: "loss",
  OTHER: "other",
} as const;

export const INVENTORY_BLOCK_MOVEMENT_TYPES = {
  BLOCK: "block",
  UNBLOCK: "unblock",
} as const;

export const INVENTORY_RESERVATION_MOVEMENT_TYPES = {
  RESERVE: "reserve",
  CONSUME: "consume",
  RELEASE: "release",
} as const;

export const INVENTORY_OPERATION_TYPES = {
  BLOCK: "inventory_block",
  UNBLOCK: "inventory_unblock",
  ADJUSTMENT: "inventory_adjustment",
  RECEIPT: "inventory_receipt",
} as const;

export const INVENTORY_LIMITS = {
  MAX_QUANTITY: 2_147_483_647,
  MAX_RECEIPT_NUMBER_LENGTH: 100,
  MAX_SUPPLIER_NAME_LENGTH: 300,
  MAX_COMMENT_LENGTH: 2_000,
} as const;

export type InventoryMovementType =
  (typeof INVENTORY_MOVEMENT_TYPES)[keyof typeof INVENTORY_MOVEMENT_TYPES];

export type InventoryBlockReason =
  (typeof INVENTORY_BLOCK_REASONS)[keyof typeof INVENTORY_BLOCK_REASONS];

export type InventoryBlockMovementType =
  (typeof INVENTORY_BLOCK_MOVEMENT_TYPES)[keyof typeof INVENTORY_BLOCK_MOVEMENT_TYPES];

export type InventoryReservationMovementType =
  (typeof INVENTORY_RESERVATION_MOVEMENT_TYPES)[keyof typeof INVENTORY_RESERVATION_MOVEMENT_TYPES];

export type InventoryOperationType =
  (typeof INVENTORY_OPERATION_TYPES)[keyof typeof INVENTORY_OPERATION_TYPES];
