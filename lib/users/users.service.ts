import { randomUUID } from "crypto";
import { z } from "zod";

import { AuditService } from "@/lib/audit/audit.service";
import { RolePolicy, UserPolicy } from "@/lib/auth";
import { hashPassword } from "@/lib/auth/password";
import { requireUser } from "@/lib/auth/permissions";
import {
  ConflictError,
  ForbiddenError,
  NotFoundError,
  ValidationError,
} from "@/lib/errors";
import { generateTemporaryPassword } from "@/lib/utils";
import { validate } from "@/lib/validation";

import { ROLE_HIERARCHY } from "@/shared/constants";
import type {
  PaginatedUsersResponse,
  Role,
  UsersQuery, 
} from "@/shared/types";
import {
  changeUserRolesSchema,
  createUserSchema,
  updateUserStatusSchema, usersQuerySchema
} from "@/shared/validation";

import { usersRepository } from "./users.repository";

const uuidSchema = z.string().uuid();

function validateId(value: string, fieldName: string): string {
  try {
    return validate(uuidSchema, value);
  } catch {
    throw new ValidationError(`Invalid ${fieldName}`);
  }
}

function getHighestRoleLevel(roles: Role[]): number {
  if (roles.length === 0) {
    throw new ForbiddenError();
  }

  return Math.max(...roles.map((role) => ROLE_HIERARCHY[role]));
}

function getRoleIds(roles: Role[], roleMap: Map<Role, string>): string[] {
  const roleIds = roles.map((role) => roleMap.get(role));

  if (roleIds.some((roleId) => !roleId)) {
    throw new ValidationError("One or more roles do not exist");
  }

  return roleIds.filter((roleId): roleId is string => Boolean(roleId));
}

export const usersService = {
  async getUsers(rawQuery?: UsersQuery): Promise<PaginatedUsersResponse> {
    const currentUser = await requireUser();

    if (!UserPolicy.canViewUsers(currentUser)) {
      throw new ForbiddenError();
    }

    const { page, limit } = validate(usersQuerySchema, rawQuery ?? {});

    const actorHierarchyLevel = getHighestRoleLevel(currentUser.roles);
    const offset = (page - 1) * limit;

    const result = await usersRepository.getUsers(actorHierarchyLevel, {
      limit,
      offset,
    });

    return {
      users: result.users,
      total: result.total,
      page,
      totalPages: Math.ceil(result.total / limit),
    };
  },

  async createUser(rawInput: unknown) {
    const currentUser = await requireUser();
    const input = validate(createUserSchema, rawInput);

    if (!UserPolicy.canCreateUser(currentUser)) {
      throw new ForbiddenError();
    }

    if (!RolePolicy.canAssignRoles(currentUser, input.roles)) {
      throw new ForbiddenError();
    }

    const email = input.email.toLowerCase();

    if (await usersRepository.emailExists(email)) {
      throw new ConflictError("A user with this email already exists");
    }

    const roleMap = await usersRepository.getRoleIds(input.roles);
    const roleIds = getRoleIds(input.roles, roleMap);

    const temporaryPassword = generateTemporaryPassword();
    const passwordHash = await hashPassword(temporaryPassword);

    const userId = randomUUID();
    const passwordResetToken = randomUUID();

    await usersRepository.createUser({
      id: userId,
      email,
      first_name: input.first_name,
      last_name: input.last_name,
      passwordHash,
      creatorId: currentUser.id,
      roleIds,
      passwordResetToken,
    });

    const user = await usersRepository.getUserById(userId);

    if (!user) {
      throw new NotFoundError("Created user could not be retrieved");
    }

    await AuditService.log({
      userId: currentUser.id,
      action: "user:create",
      entityType: "user",
      entityId: user.id,
      newValues: {
        email: user.email,
        first_name: user.first_name,
        last_name: user.last_name,
        roles: user.roles,
        is_active: user.is_active,
      },
    });

    return {
      user,
      temporaryPassword,
    };
  },

  async changeRoles(userId: string, rawInput: unknown) {
    const currentUser = await requireUser();
    const id = validateId(userId, "user ID");
    const input = validate(changeUserRolesSchema, rawInput);

    const targetUser = await usersRepository.getUserById(id);

    if (!targetUser) {
      throw new NotFoundError("User not found");
    }

    if (
      !RolePolicy.canChangeUserRoles(currentUser, targetUser.roles, input.roles)
    ) {
      throw new ForbiddenError();
    }

    const rolesUnchanged =
      targetUser.roles.length === input.roles.length &&
      targetUser.roles.every((role) => input.roles.includes(role));

    if (rolesUnchanged) {
      return targetUser;
    }

    const roleMap = await usersRepository.getRoleIds(input.roles);
    const roleIds = getRoleIds(input.roles, roleMap);

    await usersRepository.updateUserRoles(id, roleIds, currentUser.id);

    const updatedUser = await usersRepository.getUserById(id);

    if (!updatedUser) {
      throw new NotFoundError("Updated user could not be retrieved");
    }

    await AuditService.log({
      userId: currentUser.id,
      action: "user:change-role",
      entityType: "user",
      entityId: updatedUser.id,
      oldValues: {
        roles: targetUser.roles,
      },
      newValues: {
        roles: updatedUser.roles,
      },
    });

    return updatedUser;
  },

  async updateUserStatus(userId: string, rawInput: unknown) {
    const currentUser = await requireUser();
    const id = validateId(userId, "user ID");
    const input = validate(updateUserStatusSchema, rawInput);

    const targetUser = await usersRepository.getUserById(id);

    if (!targetUser) {
      throw new NotFoundError("User not found");
    }

    if (!UserPolicy.canManageUser(currentUser, targetUser.roles)) {
      throw new ForbiddenError();
    }

    if (targetUser.is_active === input.is_active) {
      return targetUser;
    }

    const statusUpdated = await usersRepository.updateUserStatus(
      id,
      input.is_active,
    );

    if (!statusUpdated) {
      throw new ConflictError(
        "User status could not be updated. Please try again.",
      );
    }

    const updatedUser = await usersRepository.getUserById(id);

    if (!updatedUser) {
      throw new NotFoundError("Updated user could not be retrieved");
    }

    await AuditService.log({
      userId: currentUser.id,
      action: input.is_active ? "user:activate" : "user:deactivate",
      entityType: "user",
      entityId: updatedUser.id,
      oldValues: {
        is_active: targetUser.is_active,
      },
      newValues: {
        is_active: updatedUser.is_active,
      },
    });

    return updatedUser;
  },
};
