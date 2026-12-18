export type AuditAction =
  | "auth:login"
  | "auth:logout"
  | "password:change"
  | "user:create"
  | "user:update"
  | "user:change-role"
  | "user:activate"
  | "user:deactivate"
  | "store:create"
  | "store:update"
  | "storage_point:create"
  | "storage_point:update"
  | "product:create"
  | "product:update"
  | "vehicle:create"
  | "vehicle:update"
  | "inventory:create"
  | "inventory:update"
  | "inventory:view"
  | "inventory:viev"
  | "inventory:adjust"
  | "inventory:receipt"
  | "shipment:create"
  | "shipment:update"
  | "shipment:cancel"
  | "shipment:complete"
  | "transfer_request:create"
  | "transfer_request:update"
  | "transfer_request:cancel"
  | "trip:create"
  | "trip:update"
  | "trip:cancel"
  | "trip:departure"
  | "trip:completion"
  | "trip:incident"
  | "trip:expense"
  | "inventory:block"
  | "inventory:unblock"
  | "inventory:confirm"
  | "storage_point_responsible:assign"
  | "storage_point_responsible:end"
  | "password:reset"
  | "password: change";

export type AuditLogInput = {
  userId?: string | null;
  action: AuditAction;
  entityType: string;
  entityId?: string | null;
  oldValues?: Record<string, unknown> | null;
  newValues?: Record<string, unknown> | null;
  metadata?: Record<string, unknown> | null;
  ipAddress?: string | null;
  userAgent?: string | null;
};
