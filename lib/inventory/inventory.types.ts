export type InventoryOverviewDbRow = {
  inventory_id: string;
  storage_point_id: string;
  storage_point_name: string;
  city: string;
  storage_point_status: "active" | "unavailable" | "closed";
  product_id: string;
  sku: string;
  product_name: string;
  weight_kg: number | string;
  volume_m3: number | string;
  physical_quantity: number;
  reserved_quantity: number;
  blocked_quantity: number;
  closure_blocked_quantity: number;
  calculated_available_quantity: number | string;
  available_quantity: number | string;
  unadjusted_available_quantity: number | string;
  updated_at: string | Date;
};

export type InventoryMovementDbRow = {
  id: string;
  inventory_id: string;
  storage_point_id: string;
  product_id: string;
  movement_type: string;
  quantity: number;
  quantity_before: number;
  quantity_after: number;
  reference_type: string | null;
  reference_id: string | null;
  reason: string | null;
  accounting_act_number: string | null;
  operation_key: string | null;
  created_by: string;
  created_at: string | Date;
};

export type InventoryBlockDbRow = {
  id: string;
  inventory_id: string;
  reason: string;
  comment: string | null;
  initial_quantity: number;
  unblocked_quantity: number;
  operation_key: string | null;
  created_by: string;
  created_at: string | Date;
};

export type InventoryBlockMovementDbRow = {
  id: string;
  block_id: string;
  movement_type: string;
  quantity: number;
  reference_type: string | null;
  reference_id: string | null;
  reason: string | null;
  comment: string | null;
  operation_key: string | null;
  created_by: string;
  created_at: string | Date;
};

export type InventoryReservationMovementDbRow = {
  id: string;
  reservation_id: string;
  movement_type: string;
  quantity: number;
  reference_type: string | null;
  reference_id: string | null;
  reason: string | null;
  operation_key: string | null;
  created_by: string;
  created_at: string | Date;
};

export type InventoryReceiptDetailsDbRow = {
  receipt_id: string;
  receipt_number: string;
  storage_point_id: string;
  storage_point_name: string;
  created_by: string;
  received_at: string | Date;
  created_at: string | Date;
  comment: string | null;
  receipt_item_id: string;
  product_id: string;
  sku: string;
  product_name: string;
  supplier_name: string;
  quantity: number;
  item_comment: string | null;
};
