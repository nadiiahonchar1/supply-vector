type DbInteger = number | string;
type DbDecimal = number | string;
type DbTimestamp = string | Date;

export type InventoryOverviewDbRow = {
  inventory_id: string;
  storage_point_id: string;
  storage_point_name: string;
  city: string;
  storage_point_status: "active" | "unavailable" | "closed";
  product_id: string;
  sku: string;
  product_name: string;
  weight_kg: DbDecimal;
  volume_m3: DbDecimal;
  physical_quantity: DbInteger;
  reserved_quantity: DbInteger;
  blocked_quantity: DbInteger;
  closure_blocked_quantity: DbInteger;
  calculated_available_quantity: DbInteger;
  available_quantity: DbInteger;
  unadjusted_available_quantity: DbInteger;
  updated_at: DbTimestamp;
};

export type InventoryMovementDbRow = {
  id: string;
  inventory_id: string;
  storage_point_id: string;
  product_id: string;
  movement_type: string;
  quantity: DbInteger;
  quantity_before: DbInteger;
  quantity_after: DbInteger;
  reference_type: string | null;
  reference_id: string | null;
  reason: string | null;
  accounting_act_number: string | null;
  operation_key: string | null;
  created_by: string;
  created_at: DbTimestamp;
};

export type InventoryBlockDbRow = {
  id: string;
  inventory_id: string;
  reason: string;
  comment: string | null;
  initial_quantity: DbInteger;
  unblocked_quantity: DbInteger;
  operation_key: string | null;
  created_by: string;
  created_at: DbTimestamp;
};

export type InventoryBlockMovementDbRow = {
  id: string;
  block_id: string;
  movement_type: string;
  quantity: DbInteger;
  reference_type: string | null;
  reference_id: string | null;
  reason: string | null;
  comment: string | null;
  operation_key: string | null;
  created_by: string;
  created_at: DbTimestamp;
};

export type InventoryReservationMovementDbRow = {
  id: string;
  reservation_id: string;
  movement_type: string;
  quantity: DbInteger;
  reference_type: string | null;
  reference_id: string | null;
  reason: string | null;
  operation_key: string | null;
  created_by: string;
  created_at: DbTimestamp;
};

export type InventoryReceiptDetailsDbRow = {
  receipt_id: string;
  receipt_number: string;
  storage_point_id: string;
  storage_point_name: string;
  created_by: string;
  received_at: DbTimestamp;
  created_at: DbTimestamp;
  comment: string | null;
  receipt_item_id: string;
  product_id: string;
  sku: string;
  product_name: string;
  supplier_name: string;
  quantity: DbInteger;
  item_comment: string | null;
};
