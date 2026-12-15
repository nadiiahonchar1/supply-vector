import type { StoragePointStatus } from "@/shared/constants";

import type {
  storagePointCloseSchema,
  storagePointCreateSchema,
  storagePointReopenSchema,
  storagePointResponsibleSchema,
  storagePointStatusSchema,
  storagePointUpdateSchema,
} from "@/shared/validation";

import type { z } from "zod";

export type StoragePoint = {
  id: string;
  name: string;
  city: string;
  address: string;
  latitude: number | null;
  longitude: number | null;
  status: StoragePointStatus;
  created_by: string | null;
  updated_by: string | null;
  created_at: string;
  updated_at: string;
};

export type StoragePointResponsible = {
  id: string;
  storage_point_id: string;
  employee_id: string;
  first_name: string;
  last_name: string;
  phone: string | null;
  employee_is_active: boolean;
  valid_from: string;
  valid_until: string | null;
  assigned_by: string | null;
  created_at: string;
};

export type StoragePointStatusHistory = {
  id: string;
  storage_point_id: string;
  old_status: StoragePointStatus;
  new_status: StoragePointStatus;
  changed_by: string | null;
  reason: string | null;
  closure_cycle_id: string | null;
  created_at: string;
};

export type StoragePointClosureCycle = {
  id: string;
  storage_point_id: string;
  closed_at: string;
  closed_by: string | null;
  reopened_at: string | null;
  reopened_by: string | null;
  closure_reason: string | null;
  reopening_reason: string | null;
  created_at: string;
};

export type StoragePointCreateInput = z.infer<typeof storagePointCreateSchema>;

export type StoragePointUpdateInput = z.infer<typeof storagePointUpdateSchema>;

export type StoragePointResponsibleInput = z.infer<
  typeof storagePointResponsibleSchema
>;

export type StoragePointStatusInput = z.infer<typeof storagePointStatusSchema>;

export type StoragePointCloseInput = z.infer<typeof storagePointCloseSchema>;

export type StoragePointReopenInput = z.infer<typeof storagePointReopenSchema>;
