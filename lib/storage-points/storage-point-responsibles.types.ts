type DbTimestamp = string | Date;

export type StoragePointResponsibleDbRow = {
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
  created_at: DbTimestamp;
};
