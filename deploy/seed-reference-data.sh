#!/bin/bash
# ==============================================================================
# ZYVEN Idempotent Production Reference Data Seeder
# Seeds only platform Categories and SubscriptionPlans matching prisma/seed.ts.
# Never deletes rows or creates demo users/merchants/passwords.
# ==============================================================================
set -euo pipefail
umask 077

DOCKER_BIN="${ZYVEN_DOCKER_BIN:-docker}"
APP_CONTAINER="${ZYVEN_APP_CONTAINER:-zyven-app}"

APP_STATUS=$("$DOCKER_BIN" inspect --format '{{.State.Status}}' "$APP_CONTAINER" 2>/dev/null || true)
if [ "$APP_STATUS" != "running" ]; then
  echo "FATAL: Application container '${APP_CONTAINER}' is not running (status='${APP_STATUS:-missing}')." >&2
  exit 1
fi

"$DOCKER_BIN" exec -i "$APP_CONTAINER" node - <<'NODE'
const { PrismaClient } = require("@prisma/client");

const AUTHORITATIVE_CATEGORIES = [
  { name: "Grocery & Essentials", slug: "grocery-essentials", icon: "ShoppingBag", displayOrder: 1, isActive: true },
  { name: "Fashion & Apparel", slug: "fashion-apparel", icon: "Shirt", displayOrder: 2, isActive: true },
  { name: "Electronics & Mobile", slug: "electronics-mobile", icon: "Smartphone", displayOrder: 3, isActive: true },
  { name: "Bakery & Confectionery", slug: "bakery-confectionery", icon: "UtensilsCrossed", displayOrder: 4, isActive: true },
  { name: "Health & Pharmacy", slug: "health-pharmacy", icon: "HeartPulse", displayOrder: 5, isActive: true },
  { name: "Books & Stationery", slug: "books-stationery", icon: "BookOpen", displayOrder: 6, isActive: true },
];

const AUTHORITATIVE_PLANS = [
  {
    name: "Introductory Launch Offer",
    code: "INTRO_PROMO",
    priceInr: 1.00,
    billingIntervalMonths: 1,
    isIntroductory: true,
    introDurationMonths: 3,
    isActive: true,
  },
  {
    name: "Standard Growth Plan",
    code: "STANDARD_MONTHLY",
    priceInr: 299.00,
    billingIntervalMonths: 1,
    isIntroductory: false,
    introDurationMonths: 0,
    isActive: true,
  },
  {
    name: "Annual Value Plan",
    code: "STANDARD_ANNUAL",
    priceInr: 2999.00,
    billingIntervalMonths: 12,
    isIntroductory: false,
    introDurationMonths: 0,
    isActive: true,
  },
];

async function main() {
  const prisma = new PrismaClient();
  try {
    const result = await prisma.$transaction(async (tx) => {
      let categoriesCreated = 0;
      let categoriesExisting = 0;
      for (const cat of AUTHORITATIVE_CATEGORIES) {
        const exists = await tx.category.findUnique({ where: { slug: cat.slug }, select: { id: true } });
        await tx.category.upsert({
          where: { slug: cat.slug },
          update: {},
          create: cat,
        });
        if (exists) {
          categoriesExisting += 1;
        } else {
          categoriesCreated += 1;
        }
      }

      let plansCreated = 0;
      let plansExisting = 0;
      for (const plan of AUTHORITATIVE_PLANS) {
        const exists = await tx.subscriptionPlan.findUnique({ where: { code: plan.code }, select: { id: true } });
        await tx.subscriptionPlan.upsert({
          where: { code: plan.code },
          update: {},
          create: plan,
        });
        if (exists) {
          plansExisting += 1;
        } else {
          plansCreated += 1;
        }
      }

      return {
        categoriesCreated,
        categoriesExisting,
        plansCreated,
        plansExisting,
        totalCategories: await tx.category.count(),
        totalPlans: await tx.subscriptionPlan.count(),
      };
    });

    console.log(
      `REFERENCE_SEED_OK categories_created=${result.categoriesCreated} categories_existing=${result.categoriesExisting} ` +
        `plans_created=${result.plansCreated} plans_existing=${result.plansExisting} ` +
        `total_categories=${result.totalCategories} total_plans=${result.totalPlans}`
    );
  } finally {
    await prisma.$disconnect();
  }
}

main().catch((err) => {
  console.error("FATAL:", err && err.message ? err.message : "Reference data seeding failed.");
  process.exit(1);
});
NODE
