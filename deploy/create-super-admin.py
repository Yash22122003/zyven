#!/usr/bin/env python3
"""
Out-of-band interactive Super Admin bootstrap for ZYVEN production.

Reads interactive input directly from a terminal (never via stdin script
collision, CLI arguments, or environment variables), validates bcrypt password
length bounds (12 chars min, 72 UTF-8 bytes max, no NUL bytes), hashes
in-memory inside zyven-app using the application's bundled bcryptjs engine
(without sending plaintext passwords to PostgreSQL), and refuses creation if
a SUPER_ADMIN or conflicting email/phone user already exists.
"""
import getpass
import json
import os
import re
import subprocess
import sys

EMAIL_RE = re.compile(r"^[^@\s]+@[^@\s]+\.[^@\s]+$")
MIN_PASSWORD_CHARS = 12
MAX_BCRYPT_BYTES = 72

NODE_SCRIPT = r"""
const fs = require("fs");
const { PrismaClient } = require("@prisma/client");

async function loadBcrypt() {
  try {
    const direct = require("bcryptjs");
    if (direct && typeof direct.hash === "function" && typeof direct.compare === "function") {
      return { hash: direct.hash.bind(direct), compare: direct.compare.bind(direct) };
    }
  } catch (_) {}

  for (const fname of fs.readdirSync(".next/server/chunks")) {
    if (!fname.endsWith(".js")) continue;
    const mod = require("./.next/server/chunks/" + fname);
    for (const fn of Object.values((mod && mod.modules) || {})) {
      if (!String(fn).includes("Invalid salt version")) continue;
      const out = { exports: {} };
      const r = () => require("crypto");
      r.d = (t, defs) => {
        for (const k of Object.keys(defs)) {
          Object.defineProperty(t, k, { enumerable: true, get: defs[k] });
        }
      };
      r.r = (t) => Object.defineProperty(t, "__esModule", { value: true });
      fn(out, out.exports, r);

      const fns = Object.values(out.exports).filter((v) => typeof v === "function");
      let hashFn = null;
      let compareFn = null;
      let probeHash = null;

      for (const candidate of fns) {
        try {
          const probe = await Promise.resolve(candidate("zyven_bcrypt_probe", 4));
          if (typeof probe === "string" && /^\$2[aby]\$04\$/.test(probe) && probe.length === 60) {
            hashFn = candidate;
            probeHash = probe;
            break;
          }
        } catch (_) {}
      }

      if (!hashFn || !probeHash) continue;

      for (const candidate of fns) {
        if (candidate === hashFn) continue;
        try {
          const ok = await Promise.resolve(candidate("zyven_bcrypt_probe", probeHash));
          const bad = await Promise.resolve(candidate("wrong_probe_value", probeHash));
          if (ok === true && bad === false) {
            compareFn = candidate;
            break;
          }
        } catch (_) {}
      }

      if (hashFn && compareFn) {
        return { hash: hashFn, compare: compareFn };
      }
    }
  }
  throw new Error("Unable to load bcryptjs hashing module inside application container.");
}

async function main() {
  let payload;
  try {
    payload = JSON.parse(fs.readFileSync(0, "utf8"));
  } catch (_) {
    throw new Error("Failed to read Super Admin payload from stdin.");
  }

  const email = String(payload.email || "").trim().toLowerCase();
  const fullName = String(payload.fullName || "").trim();
  const phone = String(payload.phone || "").trim();
  let password = String(payload.password || "");
  payload.password = "";

  if (!email || !fullName || !phone || !password) {
    throw new Error("All Super Admin fields are required.");
  }
  if (password.includes("\0") || password.length < 12 || Buffer.byteLength(password, "utf8") > 72) {
    throw new Error("Password violates bcrypt compatibility bounds (12 chars min, 72 UTF-8 bytes max, no NUL).");
  }

  const bcrypt = await loadBcrypt();
  const passwordHash = await Promise.resolve(bcrypt.hash(password, 12));
  const selfOk = await Promise.resolve(bcrypt.compare(password, passwordHash));
  password = "";

  if (!selfOk || typeof passwordHash !== "string" || !/^\$2[aby]\$12\$/.test(passwordHash) || passwordHash.length !== 60) {
    throw new Error("Generated password hash failed bcrypt verification.");
  }

  const prisma = new PrismaClient();
  try {
    const created = await prisma.$transaction(async (tx) => {
      const existingAdmin = await tx.user.findFirst({
        where: { role: "SUPER_ADMIN" },
        select: { id: true },
      });
      if (existingAdmin) {
        throw new Error("REFUSED: A SUPER_ADMIN account already exists.");
      }

      const conflict = await tx.user.findFirst({
        where: { OR: [{ email }, { phone }] },
        select: { id: true },
      });
      if (conflict) {
        throw new Error("REFUSED: An existing user already uses that email or phone. Refusing to overwrite or promote an existing user.");
      }

      return tx.user.create({
        data: {
          email,
          phone,
          fullName,
          passwordHash,
          role: "SUPER_ADMIN",
          isActive: true,
        },
        select: {
          id: true,
          email: true,
          role: true,
          isActive: true,
        },
      });
    });

    console.log(`SUPER_ADMIN_CREATED id=${created.id} email=${created.email} role=${created.role} isActive=${created.isActive}`);
  } finally {
    await prisma.$disconnect();
  }
}

main().catch((err) => {
  console.error("FATAL:", err && err.message ? err.message : "Super Admin bootstrap failed.");
  process.exit(1);
});
"""


def get_tty_streams():
    if sys.stdin.isatty():
        return sys.stdin, sys.stderr, False
    try:
        tty_in = open("/dev/tty", "r", encoding="utf-8")
        tty_out = open("/dev/tty", "w", encoding="utf-8")
        return tty_in, tty_out, True
    except OSError:
        sys.stderr.write("FATAL: Interactive TTY is required for Super Admin bootstrap.\n")
        sys.exit(1)


def read_line(tty_in, tty_out, prompt: str, default: str = "") -> str:
    tty_out.write(prompt)
    tty_out.flush()
    raw = tty_in.readline()
    if raw == "":
        raise EOFError("Unexpected end of input while reading terminal prompt.")
    val = raw.rstrip("\r\n").strip()
    return val if val else default


def prompt_credentials() -> dict:
    tty_in, tty_out, opened_tty = get_tty_streams()
    try:
        email = read_line(tty_in, tty_out, "Super Admin Email (e.g. admin@zyven.me): ").lower()
        if not EMAIL_RE.match(email):
            sys.stderr.write("FATAL: Valid Super Admin email address is required.\n")
            sys.exit(1)

        full_name = read_line(
            tty_in,
            tty_out,
            "Full Name [ZYVEN Platform Operator]: ",
            default="ZYVEN Platform Operator",
        )
        phone = read_line(
            tty_in,
            tty_out,
            "Phone [+919999000001]: ",
            default="+919999000001",
        )
        if not full_name or not phone:
            sys.stderr.write("FATAL: Full name and phone are required.\n")
            sys.exit(1)

        if opened_tty:
            pw1 = getpass.getpass("Super Admin Password (12-72 bytes): ", stream=tty_out)
            pw2 = getpass.getpass("Confirm Super Admin Password: ", stream=tty_out)
        else:
            pw1 = getpass.getpass("Super Admin Password (12-72 bytes): ")
            pw2 = getpass.getpass("Confirm Super Admin Password: ")

        if pw1 != pw2:
            sys.stderr.write("FATAL: Passwords do not match.\n")
            sys.exit(1)

        pw2 = ""
        if "\x00" in pw1:
            sys.stderr.write("FATAL: Password must not contain NUL bytes.\n")
            sys.exit(1)
        if len(pw1) < MIN_PASSWORD_CHARS:
            sys.stderr.write(f"FATAL: Password must be at least {MIN_PASSWORD_CHARS} characters long.\n")
            sys.exit(1)
        if len(pw1.encode("utf-8")) > MAX_BCRYPT_BYTES:
            sys.stderr.write(
                f"FATAL: Password exceeds bcrypt 72-byte UTF-8 maximum ({len(pw1.encode('utf-8'))} bytes).\n"
            )
            sys.exit(1)

        return {
            "email": email,
            "fullName": full_name,
            "phone": phone,
            "password": pw1,
        }
    finally:
        if opened_tty:
            tty_in.close()
            tty_out.close()


def main() -> None:
    if len(sys.argv) > 1:
        sys.stderr.write("FATAL: Do not pass credentials or options as CLI arguments.\n")
        sys.exit(1)

    docker_bin = os.environ.get("ZYVEN_DOCKER_BIN", "docker")
    app_container = os.environ.get("ZYVEN_APP_CONTAINER", "zyven-app")

    insp = subprocess.run(
        [docker_bin, "inspect", "--format", "{{.State.Status}}", app_container],
        capture_output=True,
        text=True,
    )
    if insp.returncode != 0 or insp.stdout.strip() != "running":
        sys.stderr.write(f"FATAL: Application container '{app_container}' is not running.\n")
        sys.exit(1)

    creds = prompt_credentials()
    payload_json = json.dumps(creds)
    creds["password"] = ""

    res = subprocess.run(
        [docker_bin, "exec", "-i", app_container, "node", "-e", NODE_SCRIPT],
        input=payload_json,
        text=True,
        capture_output=True,
    )
    payload_json = ""

    if res.stdout.strip():
        print(res.stdout.strip())
    if res.returncode != 0:
        if res.stderr.strip():
            sys.stderr.write(res.stderr.strip() + "\n")
        sys.exit(res.returncode)


if __name__ == "__main__":
    main()
