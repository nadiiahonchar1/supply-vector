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
