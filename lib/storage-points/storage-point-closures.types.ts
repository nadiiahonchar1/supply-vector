type DbTimestamp = string | Date;
type DbQuantity = number | string;

export type StoragePointClosureCycleRow = {
  id: string;
  storage_point_id: string;
  closed_at: DbTimestamp;
  closed_by: string | null;
  reopened_at: DbTimestamp | null;
  reopened_by: string | null;
  closure_reason: string | null;
  reopening_reason: string | null;
  created_at: DbTimestamp;
};

export type StoragePointClosureBlockRow = {
  closure_block_id: string;
  closure_cycle_id: string;
  storage_point_id: string;
  storage_point_name: string;
  inventory_id: string;
  product_id: string;
  sku: string;
  product_name: string;
  initial_quantity: DbQuantity;
  released_quantity: DbQuantity;
  remaining_blocked_quantity: DbQuantity;
  inspected_quantity: DbQuantity;
  suitable_quantity: DbQuantity;
  unsuitable_quantity: DbQuantity;
  uninspected_quantity: DbQuantity;
  reopened_at: DbTimestamp | null;
  inspection_status: string;
  closed_at: DbTimestamp;
};

export type StoragePointClosureInspectionRow = {
  id: string;
  closure_block_id: string;
  closure_cycle_id: string;
  inspected_quantity: DbQuantity;
  suitable_quantity: DbQuantity;
  unsuitable_quantity: DbQuantity;
  inspected_by: string;
  inspector_first_name: string;
  inspector_last_name: string;
  comment: string | null;
  inspected_at: DbTimestamp;
};
