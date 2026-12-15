import { requireUser } from "@/lib/auth/permissions";
import { NotFoundError, ValidationError } from "@/lib/errors";
import { sql } from "@/db";
import { storagePointClosuresRepository } from "./storage-point-closures.repository";

function isUuid(value: string): boolean {
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(
    value,
  );
}

async function ensureStoragePointExists(storagePointId: string) {
  if (!isUuid(storagePointId)) {
    throw new ValidationError("Invalid storage point ID");
  }

  const rows = await sql`
    SELECT id
    FROM storage_points
    WHERE id = ${storagePointId}
    LIMIT 1
  `;

  if (!rows[0]) {
    throw new NotFoundError("Storage point not found");
  }
}

export const storagePointClosuresService = {
  async getCycles(storagePointId: string) {
    await requireUser();
    await ensureStoragePointExists(storagePointId);

    return storagePointClosuresRepository.getCycles(storagePointId);
  },

  async getBlocks(storagePointId: string, cycleId: string) {
    await requireUser();
    await ensureStoragePointExists(storagePointId);

    if (!isUuid(cycleId)) {
      throw new ValidationError("Invalid closure cycle ID");
    }

    const cycle = await storagePointClosuresRepository.getCycleById(
      storagePointId,
      cycleId,
    );

    if (!cycle) {
      throw new NotFoundError("Storage point closure cycle not found");
    }

    return storagePointClosuresRepository.getBlocks(storagePointId, cycleId);
  },

  async getInspections(storagePointId: string, blockId: string) {
    await requireUser();
    await ensureStoragePointExists(storagePointId);

    if (!isUuid(blockId)) {
      throw new ValidationError("Invalid closure block ID");
    }

    const block = await storagePointClosuresRepository.getBlockById(
      storagePointId,
      blockId,
    );

    if (!block) {
      throw new NotFoundError("Closure block not found");
    }

    return storagePointClosuresRepository.getInspections(blockId);
  },
};
