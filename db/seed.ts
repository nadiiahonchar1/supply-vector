import { config } from "dotenv";
config({ path: ".env.local" });
config();

import bcrypt from "bcryptjs";
let sql: typeof import("./index").sql;

const IDS = {
  users: {
    admin: "10000000-0000-4000-8000-000000000001",
    manager: "10000000-0000-4000-8000-000000000002",
    operator: "10000000-0000-4000-8000-000000000003",
    driver: "10000000-0000-4000-8000-000000000004",
  },
  employees: {
    manager: "20000000-0000-4000-8000-000000000001",
    operator: "20000000-0000-4000-8000-000000000002",
    driver: "20000000-0000-4000-8000-000000000003",
  },
  storagePoints: {
    kyiv: "30000000-0000-4000-8000-000000000001",
    lviv: "30000000-0000-4000-8000-000000000002",
    dnipro: "30000000-0000-4000-8000-000000000003",
  },
  products: {
    boxes: "40000000-0000-4000-8000-000000000001",
    cables: "40000000-0000-4000-8000-000000000002",
    lamps: "40000000-0000-4000-8000-000000000003",
    gloves: "40000000-0000-4000-8000-000000000004",
  },
  vehicle: "50000000-0000-4000-8000-000000000001",
  licenseCategory: "60000000-0000-4000-8000-000000000001",
  authorizations: {
    license: "70000000-0000-4000-8000-000000000001",
    vehicle: "70000000-0000-4000-8000-000000000002",
  },
  responsibleAssignments: {
    kyiv: "80000000-0000-4000-8000-000000000001",
    lviv: "80000000-0000-4000-8000-000000000002",
    dnipro: "80000000-0000-4000-8000-000000000003",
  },
  receipts: {
    kyiv: "90000000-0000-4000-8000-000000000001",
    lviv: "90000000-0000-4000-8000-000000000002",
    dnipro: "90000000-0000-4000-8000-000000000003",
  },
} as const;

const TEST_PASSWORD = "SupplyVector!2026";

async function seedUsers() {
  const passwordHash = await bcrypt.hash(TEST_PASSWORD, 12);

  const users = [
    {
      id: IDS.users.admin,
      email: "admin@supplyvector.test",
      firstName: "System",
      lastName: "Administrator",
      role: "superadmin",
    },
    {
      id: IDS.users.manager,
      email: "manager@supplyvector.test",
      firstName: "Olena",
      lastName: "Manager",
      role: "manager",
    },
    {
      id: IDS.users.operator,
      email: "operator@supplyvector.test",
      firstName: "Andrii",
      lastName: "Operator",
      role: "operator",
    },
    {
      id: IDS.users.driver,
      email: "driver@supplyvector.test",
      firstName: "Maksym",
      lastName: "Driver",
      role: "operator",
    },
  ];

  for (const user of users) {
    await sql`
      INSERT INTO users (
        id,
        email,
        password_hash,
        first_name,
        last_name,
        is_active
      )
      VALUES (
        ${user.id},
        ${user.email},
        ${passwordHash},
        ${user.firstName},
        ${user.lastName},
        TRUE
      )
      ON CONFLICT (id) DO UPDATE SET
        email = EXCLUDED.email,
        password_hash = EXCLUDED.password_hash,
        first_name = EXCLUDED.first_name,
        last_name = EXCLUDED.last_name,
        is_active = TRUE,
        deleted_at = NULL,
        deleted_by = NULL,
        updated_at = NOW()
    `;

    await sql`
      INSERT INTO user_roles (user_id, role_id, assigned_by)
      SELECT
        ${user.id},
        r.id,
        ${IDS.users.admin}
      FROM roles r
      WHERE r.code = ${user.role}
      ON CONFLICT (user_id, role_id) DO NOTHING
    `;
  }
}

async function seedEmployees() {
  const employees = [
    {
      id: IDS.employees.manager,
      userId: IDS.users.manager,
      firstName: "Olena",
      lastName: "Manager",
    },
    {
      id: IDS.employees.operator,
      userId: IDS.users.operator,
      firstName: "Andrii",
      lastName: "Operator",
    },
    {
      id: IDS.employees.driver,
      userId: IDS.users.driver,
      firstName: "Maksym",
      lastName: "Driver",
    },
  ];

  for (const employee of employees) {
    await sql`
      INSERT INTO employees (
        id,
        user_id,
        first_name,
        last_name,
        is_active,
        created_by,
        updated_by
      )
      VALUES (
        ${employee.id},
        ${employee.userId},
        ${employee.firstName},
        ${employee.lastName},
        TRUE,
        ${IDS.users.admin},
        ${IDS.users.admin}
      )
      ON CONFLICT (id) DO UPDATE SET
        user_id = EXCLUDED.user_id,
        first_name = EXCLUDED.first_name,
        last_name = EXCLUDED.last_name,
        is_active = TRUE,
        updated_by = EXCLUDED.updated_by,
        updated_at = NOW()
    `;
  }
}

async function seedStoragePoints() {
  const points = [
    {
      id: IDS.storagePoints.kyiv,
      name: "Kyiv Central Point",
      city: "Kyiv",
      address: "12 Promyslova Street",
      latitude: 50.4501,
      longitude: 30.5234,
      responsibleId: IDS.employees.manager,
      assignmentId: IDS.responsibleAssignments.kyiv,
    },
    {
      id: IDS.storagePoints.lviv,
      name: "Lviv Distribution Point",
      city: "Lviv",
      address: "8 Zelena Street",
      latitude: 49.8397,
      longitude: 24.0297,
      responsibleId: IDS.employees.operator,
      assignmentId: IDS.responsibleAssignments.lviv,
    },
    {
      id: IDS.storagePoints.dnipro,
      name: "Dnipro Storage Point",
      city: "Dnipro",
      address: "21 Naberezhna Street",
      latitude: 48.4647,
      longitude: 35.0462,
      responsibleId: IDS.employees.manager,
      assignmentId: IDS.responsibleAssignments.dnipro,
    },
  ];

  for (const point of points) {
    await sql`
      INSERT INTO storage_points (
        id,
        name,
        city,
        address,
        latitude,
        longitude,
        status,
        created_by,
        updated_by
      )
      VALUES (
        ${point.id},
        ${point.name},
        ${point.city},
        ${point.address},
        ${point.latitude},
        ${point.longitude},
        'active',
        ${IDS.users.admin},
        ${IDS.users.admin}
      )
      ON CONFLICT (id) DO UPDATE SET
        name = EXCLUDED.name,
        city = EXCLUDED.city,
        address = EXCLUDED.address,
        latitude = EXCLUDED.latitude,
        longitude = EXCLUDED.longitude,
        status = 'active',
        updated_by = EXCLUDED.updated_by,
        updated_at = NOW()
    `;

    await sql`
      INSERT INTO storage_point_responsibles (
        id,
        storage_point_id,
        employee_id,
        valid_from,
        assigned_by
      )
      VALUES (
        ${point.assignmentId},
        ${point.id},
        ${point.responsibleId},
        CURRENT_DATE,
        ${IDS.users.admin}
      )
      ON CONFLICT (id) DO NOTHING
    `;
  }
}

async function seedProducts() {
  const products = [
    {
      id: IDS.products.boxes,
      sku: "SV-BOX-001",
      name: "Standard Cardboard Box",
      description: "Standard logistics packaging box",
      weight: 1.2,
      volume: 0.08,
    },
    {
      id: IDS.products.cables,
      sku: "SV-CBL-002",
      name: "Power Cable 10m",
      description: "Industrial power cable",
      weight: 3.5,
      volume: 0.012,
    },
    {
      id: IDS.products.lamps,
      sku: "SV-LMP-003",
      name: "LED Work Lamp",
      description: "Portable LED work lamp",
      weight: 0.8,
      volume: 0.006,
    },
    {
      id: IDS.products.gloves,
      sku: "SV-GLV-004",
      name: "Protective Work Gloves",
      description: "Reusable protective gloves",
      weight: 0.15,
      volume: 0.001,
    },
  ];

  for (const product of products) {
    await sql`
      INSERT INTO products (
        id,
        sku,
        name,
        description,
        weight_kg,
        volume_m3,
        is_active,
        created_by,
        updated_by
      )
      VALUES (
        ${product.id},
        ${product.sku},
        ${product.name},
        ${product.description},
        ${product.weight},
        ${product.volume},
        TRUE,
        ${IDS.users.admin},
        ${IDS.users.admin}
      )
      ON CONFLICT (id) DO UPDATE SET
        sku = EXCLUDED.sku,
        name = EXCLUDED.name,
        description = EXCLUDED.description,
        weight_kg = EXCLUDED.weight_kg,
        volume_m3 = EXCLUDED.volume_m3,
        is_active = TRUE,
        updated_by = EXCLUDED.updated_by,
        updated_at = NOW()
    `;
  }
}

async function seedVehicleAndDriver() {
  await sql`
    INSERT INTO vehicles (
      id,
      registration_number,
      brand,
      model,
      max_weight_kg,
      max_volume_m3,
      status,
      comment,
      created_by,
      updated_by
    )
    VALUES (
      ${IDS.vehicle},
      'AA-SV-2026',
      'Mercedes-Benz',
      'Sprinter',
      1500,
      10,
      'active',
      'Seed vehicle for development and workflow testing',
      ${IDS.users.admin},
      ${IDS.users.admin}
    )
    ON CONFLICT (id) DO UPDATE SET
      registration_number = EXCLUDED.registration_number,
      brand = EXCLUDED.brand,
      model = EXCLUDED.model,
      max_weight_kg = EXCLUDED.max_weight_kg,
      max_volume_m3 = EXCLUDED.max_volume_m3,
      status = 'active',
      updated_by = EXCLUDED.updated_by,
      updated_at = NOW()
  `;

  await sql`
    INSERT INTO driver_license_categories (id, code, name)
    VALUES (
      ${IDS.licenseCategory},
      'B',
      'Category B'
    )
    ON CONFLICT (id) DO NOTHING
  `;

  await sql`
    INSERT INTO employee_driver_licenses (
      id,
      employee_id,
      license_category_id,
      valid_from,
      valid_until,
      created_by
    )
    VALUES (
      ${IDS.authorizations.license},
      ${IDS.employees.driver},
      ${IDS.licenseCategory},
      CURRENT_DATE - INTERVAL '1 year',
      CURRENT_DATE + INTERVAL '5 years',
      ${IDS.users.admin}
    )
    ON CONFLICT (id) DO NOTHING
  `;

  await sql`
    INSERT INTO employee_vehicle_authorizations (
      id,
      employee_id,
      vehicle_id,
      valid_from,
      valid_until,
      created_by
    )
    VALUES (
      ${IDS.authorizations.vehicle},
      ${IDS.employees.driver},
      ${IDS.vehicle},
      CURRENT_DATE - INTERVAL '1 year',
      CURRENT_DATE + INTERVAL '1 year',
      ${IDS.users.admin}
    )
    ON CONFLICT (id) DO NOTHING
  `;
}

async function seedInventoryReceipts() {
  const receipts = [
    {
      storagePointId: IDS.storagePoints.kyiv,
      receiptNumber: "SEED-KYIV-001",
      operationKey: IDS.receipts.kyiv,
      comment: "Initial development stock for Kyiv",
      items: [
        {
          product_id: IDS.products.boxes,
          quantity: 120,
          supplier_name: "Demo Packaging Supplier",
        },
        {
          product_id: IDS.products.cables,
          quantity: 45,
          supplier_name: "Demo Electrical Supplier",
        },
        {
          product_id: IDS.products.lamps,
          quantity: 60,
          supplier_name: "Demo Lighting Supplier",
        },
        {
          product_id: IDS.products.gloves,
          quantity: 200,
          supplier_name: "Demo Safety Supplier",
        },
      ],
    },
    {
      storagePointId: IDS.storagePoints.lviv,
      receiptNumber: "SEED-LVIV-001",
      operationKey: IDS.receipts.lviv,
      comment: "Initial development stock for Lviv",
      items: [
        {
          product_id: IDS.products.boxes,
          quantity: 70,
          supplier_name: "Demo Packaging Supplier",
        },
        {
          product_id: IDS.products.cables,
          quantity: 25,
          supplier_name: "Demo Electrical Supplier",
        },
        {
          product_id: IDS.products.lamps,
          quantity: 35,
          supplier_name: "Demo Lighting Supplier",
        },
        {
          product_id: IDS.products.gloves,
          quantity: 100,
          supplier_name: "Demo Safety Supplier",
        },
      ],
    },
    {
      storagePointId: IDS.storagePoints.dnipro,
      receiptNumber: "SEED-DNIPRO-001",
      operationKey: IDS.receipts.dnipro,
      comment: "Initial development stock for Dnipro",
      items: [
        {
          product_id: IDS.products.boxes,
          quantity: 50,
          supplier_name: "Demo Packaging Supplier",
        },
        {
          product_id: IDS.products.cables,
          quantity: 20,
          supplier_name: "Demo Electrical Supplier",
        },
        {
          product_id: IDS.products.lamps,
          quantity: 25,
          supplier_name: "Demo Lighting Supplier",
        },
        {
          product_id: IDS.products.gloves,
          quantity: 80,
          supplier_name: "Demo Safety Supplier",
        },
      ],
    },
  ];

  for (const receipt of receipts) {
    await sql`
      SELECT register_inventory_receipt(
        ${receipt.storagePointId}::UUID,
        ${receipt.receiptNumber},
        ${IDS.users.admin}::UUID,
        ${receipt.operationKey}::UUID,
        ${JSON.stringify(receipt.items)}::JSONB,
        ${receipt.comment}
      )
    `;
  }
}

async function main() {
  const database = await import("./index");
  sql = database.sql;

  console.log("Seeding SupplyVector development data...");

  await seedUsers();
  console.log("✓ Users and roles");

  await seedEmployees();
  console.log("✓ Employees");

  await seedStoragePoints();
  console.log("✓ Storage points and responsible employees");

  await seedProducts();
  console.log("✓ Products");

  await seedVehicleAndDriver();
  console.log("✓ Vehicle and driver qualifications");

  await seedInventoryReceipts();
  console.log("✓ Inventory receipts and stock movements");

  console.log("\nSupplyVector seed completed.");
  console.log("Test accounts:");
  console.log("  admin@supplyvector.test");
  console.log("  manager@supplyvector.test");
  console.log("  operator@supplyvector.test");
  console.log("  driver@supplyvector.test");
  console.log(`Shared development password: ${TEST_PASSWORD}`);
}

main().catch((error: unknown) => {
  console.error("SupplyVector seed failed:", error);
  process.exitCode = 1;
});
