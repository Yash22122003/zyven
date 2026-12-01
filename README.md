<div align="center">

# ZYVEN

### *Local Businesses. Digital Possibilities.*

**Production Multi-Tenant Digital Commerce & Storefront Infrastructure**

[![Live Status](https://img.shields.io/badge/Production-Live%20at%20zyven.me-10b981?style=for-the-badge)](https://zyven.me)
[![Health Endpoint](https://img.shields.io/badge/Health-%2Fapi%2Fhealth%20200%20OK-059669?style=for-the-badge)](https://zyven.me/api/health)
[![Next.js](https://img.shields.io/badge/Next.js-14.2.15-000000?style=for-the-badge&logo=nextdotjs)](https://nextjs.org/)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-16-4169E1?style=for-the-badge&logo=postgresql&logoColor=white)](https://www.postgresql.org/)
[![Prisma](https://img.shields.io/badge/Prisma-5.22.0-2D3748?style=for-the-badge&logo=prisma)](https://www.prisma.io/)
[![AWS EC2 ARM64](https://img.shields.io/badge/AWS-EC2%20ARM64%20%7C%20ECR%20%7C%20SSM-FF9900?style=for-the-badge&logo=amazonwebservices&logoColor=white)](docs/DEPLOYMENT.md)
[![Cloudflare Tunnel](https://img.shields.io/badge/Cloudflare-Zero%20Trust%20Tunnel-F38020?style=for-the-badge&logo=cloudflare&logoColor=white)](docs/CLOUDFLARE_CHECKLIST.md)

[Live Platform](https://zyven.me) · [Explore Stores](https://zyven.me/explore) · [Health Check](https://zyven.me/api/health) · [Deployment Architecture](docs/DEPLOYMENT.md)

</div>

---

## Overview

**ZYVEN** is live in production at **[https://zyven.me](https://zyven.me)**.

It is a multi-tenant local commerce infrastructure platform built to bring neighborhood retail businesses online with zero storefront friction—combining isolated merchant storefronts (`zyven.me/<slug>`), concurrency-safe real-time inventory reservations, Razorpay and UPI checkout workflows, deterministic pickup fulfillment, subscription-gated merchant activation, and zero-port-exposure cloud infrastructure.

---

## Production Architecture

ZYVEN runs on **AWS EC2 (`ap-south-1`, `arm64`)** behind **Cloudflare Zero Trust Tunnel** with zero public inbound ports exposed on the host and strict runtime separation between ingress, application containers, secrets, and persistent PostgreSQL storage.

```mermaid
flowchart LR
    Client["Customer / Merchant Browser"] -->|HTTPS Edge + WAF| CF["Cloudflare Edge (zyven.me)"]
    CF -->|Outbound Encrypted Tunnel| Tunnel["zyven-tunnel (cloudflared 65532:65532)"]
    subgraph DockerNet["Docker Internal Bridge (zyven-internal)"]
        Tunnel -->|HTTP :3000| App["zyven-app (Next.js 14 Standalone, UID 1001)"]
        Migrator["Prisma Migrator (prismauser, one-shot)"] -->|migrate deploy| DB["zyven-db (PostgreSQL 16 Alpine)"]
        App -->|Prisma Query / FOR UPDATE| DB
    end
    DB -->|PGDATA| EBS["Encrypted EBS gp3 XFS (/mnt/data/postgres)"]
    SSM["AWS SSM Parameter Store (KMS)"] -->|zyven-start JSON fetch| Vault["/run/zyven (root 0700 tmpfs)"]
    Vault -.->|.env 0600| App
    Vault -.->|.env 0600| DB
    Vault -.->|tunnel.token 0440 root:65532| Tunnel
```

### Live Infrastructure Highlights

| Layer | Implementation |
| :--- | :--- |
| **Ingress & Edge Security** | Outbound-only `cloudflare/cloudflared:2026.10.7` (`--token-file /etc/cloudflared/token`), TLS enforcement, HSTS, Bot Fight Mode, and WAF rate limiting. Zero open EC2 host ports. |
| **Application Runtime** | Multi-stage `node:20-alpine` (`output: 'standalone'`) running under unprivileged `nextjs` (`UID 1001`), backed by `/api/health` (`SELECT 1` DB readiness probe). |
| **Database & Persistence** | `postgres:16-alpine` pinned by immutable digest, storing `PGDATA` on a dedicated XFS EBS volume (`ZYVEN_DATA`) validated by NVMe serial, UUID, `/etc/fstab`, and `.zyven_ebs_mounted` sentinels before startup. |
| **Immutable Artifacts** | All 4 Compose services (`db`, `migrate`, `app`, `tunnel`) are pinned to `@sha256:` image digests and gated for `arm64` architecture on pull. |
| **Zero-Secret-Leak Runtime Vault** | Secrets live only in root-owned `0700 tmpfs` (`/run/zyven/.env` at `0600`, `/run/zyven/tunnel.token` at `0440 root:65532`), parsed strictly from SSM JSON in Python with ephemeral `DOCKER_CONFIG` ECR auth cleanup. |

---

## Key Platform Capabilities

### 1. Multi-Tenant Storefronts & Marketplace Discovery
* Dedicated store URLs (`/<slug>`), store-scoped checkout (`/[slug]/checkout`), and live order tracking (`/[slug]/orders/[orderNumber]`).
* Marketplace catalog discovery (`/`, `/explore`) across 6 retail categories (`Grocery & Essentials`, `Fashion & Apparel`, `Electronics & Mobile`, `Bakery & Confectionery`, `Health & Pharmacy`, `Books & Stationery`).
* Strict reserved-slug validation ([`src/lib/reserved-slugs.ts`](src/lib/reserved-slugs.ts)) prevents tenant storefronts from colliding with platform routes (`/admin`, `/dashboard`, `/api`, `/account`, `/onboarding`, etc.).

### 2. Concurrency-Safe Stock Reservation
* Checkout acquires PostgreSQL row-level locks (`SELECT ... FROM inventory ... FOR UPDATE`) inside a Prisma transaction ([`src/lib/inventory.ts`](src/lib/inventory.ts)).
* Prevents overselling under concurrent requests by validating `quantityOnHand - quantityReserved`, recording every stock delta in an `InventoryMovement` ledger.

### 3. Deterministic Order State Machine
Enforced server-side transitions in [`src/lib/order-machine.ts`](src/lib/order-machine.ts):

```text
PENDING ──▶ ACCEPTED ──▶ PREPARING ──▶ READY_FOR_PICKUP ──▶ COLLECTED (clears reservation, decrements stock)
   │            │            │                │
   └────────────┴────────────┴────────────────┴──▶ CANCELLED / REJECTED / EXPIRED (releases reserved stock)
```

### 4. Payments & Idempotent Webhooks
* **Razorpay Online Checkout & Merchant Subscriptions** ([`src/lib/razorpay.ts`](src/lib/razorpay.ts)): Lazy credential initialization, server-side HMAC-SHA256 payment verification, and timing-safe (`crypto.timingSafeEqual`) raw-body webhook validation ([`src/app/api/payment/razorpay/webhook/route.ts`](src/app/api/payment/razorpay/webhook/route.ts)) with duplicate-event idempotency.
* **Merchant Direct UPI QR** ([`src/lib/upi.ts`](src/lib/upi.ts)): Supports direct store UPI QR payloads and transaction reference tracking.

### 5. Subscription-Gated Merchant Governance & RBAC
* **Three roles**: `CUSTOMER`, `MERCHANT`, and `SUPER_ADMIN`.
* Newly registered merchants select a plan (`INTRO_PROMO` ₹1 launch promo for 3 months, `STANDARD_MONTHLY` ₹299/mo, or `STANDARD_ANNUAL` ₹2,999/yr) and unlock `/dashboard/*` only upon reaching `MerchantStatus.ACTIVE` ([`src/middleware.ts`](src/middleware.ts), [`src/lib/auth.ts`](src/lib/auth.ts)).
* **Production Hardening**: `ENABLE_DEMO_LOGIN="false"`, `ALLOW_PROD_SEED="false"`, and demo authentication returns HTTP `404` whenever `NODE_ENV === 'production'`.

---

## Tech Stack

| Category | Technology |
| :--- | :--- |
| **Framework** | Next.js `14.2.15` (App Router, `standalone` output), React `18`, TypeScript `5` |
| **Styling & UI** | Tailwind CSS `3.4.1`, `lucide-react`, `clsx`, `tailwind-merge` |
| **Database & ORM** | PostgreSQL `16`, Prisma `5.22.0` (`@prisma/client`) |
| **Validation & Auth** | Zod `4.6.7`, `bcryptjs`, `jsonwebtoken` (Edge-compatible JWT middleware verification) |
| **Payments** | `razorpay` `2.9.8`, `qrcode` |
| **Infrastructure** | Docker Compose, AWS EC2 (`arm64`), AWS ECR, AWS SSM Parameter Store, Cloudflare Tunnel, systemd |

---

## Repository Layout

```text
Zyven/
├── prisma/
│   ├── schema.prisma               # 15 PostgreSQL models & 8 enums
│   ├── seed.ts                     # Development seed script (blocked in production)
│   └── migrations/                 # Prisma SQL migrations (0_init baseline)
├── src/
│   ├── app/
│   │   ├── [slug]/                 # Multi-tenant storefront, checkout, and order tracking
│   │   ├── account/                # Customer profile & order history
│   │   ├── admin/                  # Super Admin governance console (/admin/businesses, /admin/plans)
│   │   ├── api/                    # Route Handlers (auth, checkout, marketplace, merchant, orders, payments, health)
│   │   ├── dashboard/              # Active merchant portal (orders, products, inventory, settings, subscription)
│   │   └── onboarding/             # Plan selection & subscription checkout flow
│   ├── components/                 # Shared UI, Navbar, CartDrawer, UPI cards
│   ├── context/                    # Client CartContext
│   ├── lib/                        # Auth, Prisma client, inventory locking, order state machine, Razorpay/UPI
│   └── middleware.ts               # Edge RBAC & MerchantStatus route protection
├── deploy/
│   ├── docker-compose.prod.yml     # Canonical production Compose stack (immutable @sha256 digests)
│   ├── zyven-start.sh              # Production runtime startup, vault, EBS, arch & health gate
│   ├── seed-reference-data.sh      # Idempotent production Category & SubscriptionPlan seeder
│   ├── create-super-admin.py       # Interactive out-of-band Super Admin bootstrap (stdin/in-container bcryptjs)
│   ├── zyven.service               # Systemd unit for boot orchestration
│   ├── crypto-gcm.js               # AES-256-GCM authenticated backup encryption helper
│   ├── IAM_POLICY.json             # Least-privilege EC2 IAM policy (ECR pull + SSM read + KMS decrypt)
│   └── provision-dryrun.sh         # AWS provisioning dry-run reference
├── docs/                           # Operational runbooks (SSM layout, Cloudflare checklist, backup/monitoring)
├── scripts/
│   └── provision-super-admin.ts    # CLI Super Admin provisioning helper for TypeScript environments
├── tests/
│   └── integration.ts              # Integration & multi-tenant isolation test suite (50 assertions)
└── Dockerfile                      # Multi-stage builder, migrator (UID 1001), and standalone runner (UID 1001)
```

---

## Local Development

### Prerequisites
* Node.js `20+`
* PostgreSQL `16` running locally

### Setup & Run

1. **Install dependencies:**
   ```bash
   npm install
   ```

2. **Configure environment variables:**
   Copy the template from [`.env.example`](.env.example) to `.env` and update your local database credentials and JWT secret:
   ```bash
   cp .env.example .env
   ```

3. **Apply database migrations and seed development data:**
   ```bash
   npx prisma migrate dev
   npx prisma db seed
   ```

4. **Start the development server:**
   ```bash
   npm run dev
   ```
   Open [http://localhost:3000](http://localhost:3000).

### Verification Commands

```bash
# Schema, TypeScript, lint, and production standalone build
npx prisma validate
npx tsc --noEmit
npm run lint
npm run build

# Multi-tenant concurrency, order state machine, and Razorpay webhook integration suite
npx tsx tests/integration.ts
```

---

## Production Operations Reference

Production orchestration lives in [`deploy/`](deploy/) and [`docs/`](docs/):

* **Start / Verify Stack:** [`deploy/zyven-start.sh`](deploy/zyven-start.sh) validates `/mnt/data` EBS volume identity (`xfs`, `ZYVEN_DATA`, UUID, sentinel files), fetches `/zyven/prod/*` from AWS SSM Parameter Store into `/run/zyven` (`tmpfs`), checks `DATABASE_URL` against `POSTGRES_PASSWORD`, pulls digest-pinned `arm64` images with ephemeral ECR credentials, and executes ordered startup (`db` -> `migrate` -> `app` -> `tunnel`) with container health verification.
* **Seed Authoritative Reference Data:** [`deploy/seed-reference-data.sh`](deploy/seed-reference-data.sh) idempotently seeds the 6 categories and 3 subscription plans without touching demo records or existing plan prices.
* **Out-of-Band Super Admin Creation:** [`deploy/create-super-admin.py`](deploy/create-super-admin.py) reads credentials interactively from a terminal TTY, hashes inside `zyven-app` in-memory via `bcryptjs`, refuses promotion/overwrite of existing users, and prevents plaintext passwords from touching CLI arguments, environment variables, or PostgreSQL logs.
* **Runbooks:**
  * [`docs/DEPLOYMENT.md`](docs/DEPLOYMENT.md) — VPC, migration governance, and network isolation overview
  * [`docs/PARAMETER_STORE.md`](docs/PARAMETER_STORE.md) — Production SSM `/zyven/prod/` inventory
  * [`docs/CLOUDFLARE_CHECKLIST.md`](docs/CLOUDFLARE_CHECKLIST.md) — DNS, Cloudflare Tunnel routing, SSL/TLS, WAF rate limits, and webhook checklist
  * [`docs/BACKUP_RUNBOOK.md`](docs/BACKUP_RUNBOOK.md) & [`docs/MONITORING_RUNBOOK.md`](docs/MONITORING_RUNBOOK.md) — Encrypted backup & monitoring procedures

---

<div align="center">

Built with Node.js, Next.js 14, Prisma, PostgreSQL 16, AWS, and Cloudflare Zero Trust — Live at **[https://zyven.me](https://zyven.me)**

</div>
