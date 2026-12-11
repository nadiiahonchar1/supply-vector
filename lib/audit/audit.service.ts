import { sql } from "@/db";

import type { AuditLogInput } from "@/lib/audit/audit.types";

export class AuditService {
  static async log(input: AuditLogInput): Promise<void> {
    await sql`
      INSERT INTO audit_logs (
        user_id,
        action,
        entity_type,
        entity_id,
        old_values,
        new_values,
        metadata,
        ip_address,
        user_agent
      )
      VALUES (
        ${input.userId ?? null},
        ${input.action},
        ${input.entityType},
        ${input.entityId ?? null},
        ${input.oldValues ? JSON.stringify(input.oldValues) : null}::jsonb,
        ${input.newValues ? JSON.stringify(input.newValues) : null}::jsonb,
        ${input.metadata ? JSON.stringify(input.metadata) : null}::jsonb,
        ${input.ipAddress ?? null}::inet,
        ${input.userAgent ?? null}
      )
    `;
  }
}