type DbDecimal = number | string;
type DbTimestamp = string | Date;

export type StoragePointDbRow = {
  id: string;
  name: string;
  city: string;
  address: string;
  latitude: DbDecimal | null;
  longitude: DbDecimal | null;
  status: string;
  created_by: string | null;
  updated_by: string | null;
  created_at: DbTimestamp;
  updated_at: DbTimestamp;
};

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