#!/bin/bash
# ==============================================================================
# ZYVEN Production Runtime Startup & Verification Script (/usr/local/bin/zyven-start)
# ==============================================================================
set -euo pipefail
umask 077

REGION="${ZYVEN_AWS_REGION:-ap-south-1}"
PARAM_PATH="${ZYVEN_PARAM_PATH:-/zyven/prod}"
DATA_DIR="${ZYVEN_DATA_DIR:-/mnt/data}"
PG_DATA_DIR="${DATA_DIR}/postgres"
VAULT_DIR="${ZYVEN_VAULT_DIR:-/run/zyven}"
ENV_FILE="${VAULT_DIR}/.env"
TOKEN_FILE="${VAULT_DIR}/tunnel.token"
COMPOSE_FILE="${ZYVEN_COMPOSE_FILE:-/opt/zyven/repo/deploy/docker-compose.prod.yml}"
COMPOSE_PROJECT="${ZYVEN_COMPOSE_PROJECT:-zyven}"
REGISTRY="532787445442.dkr.ecr.ap-south-1.amazonaws.com"
UUID_STATE_FILE="${ZYVEN_UUID_STATE_FILE:-/etc/zyven/data-volume.uuid}"
FSTAB_FILE="${ZYVEN_FSTAB_FILE:-/etc/fstab}"
SYS_BLOCK_DIR="${ZYVEN_SYS_BLOCK_DIR:-/sys/block}"
EBSNVME_BIN="${ZYVEN_EBSNVME_BIN:-/sbin/ebsnvme-id}"
DEFAULT_EXPECTED_UUID="4192f754-fed7-41bc-b996-5c4de4ab9b9f"
CLOUDFLARED_GID="65532"

SSM_JSON_FILE=""
TARGET_VOL_JSON_FILE=""
DOCKER_CONFIG_TMP=""

cleanup_temp_files() {
  if [ -n "${DOCKER_CONFIG_TMP:-}" ]; then
    DOCKER_CONFIG="$DOCKER_CONFIG_TMP" docker logout "$REGISTRY" >/dev/null 2>&1 || true
    if [ -e "$DOCKER_CONFIG_TMP" ]; then
      rm -rf "$DOCKER_CONFIG_TMP" 2>/dev/null || true
    fi
  fi
  if [ -n "${SSM_JSON_FILE:-}" ] && [ -e "$SSM_JSON_FILE" ]; then
    rm -f "$SSM_JSON_FILE" 2>/dev/null || true
  fi
  if [ -n "${TARGET_VOL_JSON_FILE:-}" ] && [ -e "$TARGET_VOL_JSON_FILE" ]; then
    rm -f "$TARGET_VOL_JSON_FILE" 2>/dev/null || true
  fi
}
trap cleanup_temp_files EXIT INT TERM

if [ "${ZYVEN_SKIP_ROOT_CHECK:-0}" != "1" ] && [ "$(id -u)" -ne 0 ]; then
  echo "FATAL: zyven-start must be executed as root." >&2
  exit 1
fi

for req_cmd in aws docker python3 findmnt mountpoint blkid lsblk stat awk; do
  if ! command -v "$req_cmd" >/dev/null 2>&1; then
    echo "FATAL: Required system command '$req_cmd' is not installed or not in PATH." >&2
    exit 1
  fi
done

ensure_safe_target_file() {
  local path="$1"
  if [ -L "$path" ]; then
    echo "FATAL: $path is a symbolic link. Unsafe symlinks are forbidden." >&2
    exit 1
  fi
  if [ -d "$path" ]; then
    echo "FATAL: $path is an unexpected directory. Please remove it manually before proceeding." >&2
    exit 1
  fi
  if [ -e "$path" ] && [ ! -f "$path" ]; then
    echo "FATAL: $path is not a regular file." >&2
    exit 1
  fi
}

verify_secret_file() {
  local path="$1"
  local label="$2"
  local expected_owner="$3"
  local expected_mode="$4"
  local meta owner mode

  if [ -L "$path" ] || [ ! -f "$path" ] || [ ! -s "$path" ]; then
    echo "FATAL: $label ($path) is missing, empty, or not a regular file." >&2
    exit 1
  fi

  meta=$(stat -c '%u:%g %a' "$path" 2>/dev/null || true)
  owner="${meta%% *}"
  mode="${meta#* }"

  if [ -z "$meta" ] || [ "$owner" != "$expected_owner" ]; then
    echo "FATAL: $label ($path) has unexpected ownership '${owner:-unknown}' (expected '$expected_owner')." >&2
    exit 1
  fi
  if [ "$mode" != "$expected_mode" ]; then
    echo "FATAL: $label ($path) has insecure permissions '${mode:-unknown}' (expected '$expected_mode')." >&2
    exit 1
  fi
}

resolve_expected_data_uuid() {
  if [ -n "${ZYVEN_EXPECTED_DATA_UUID:-}" ]; then
    printf '%s' "$ZYVEN_EXPECTED_DATA_UUID"
    return 0
  fi
  if [ -L "$UUID_STATE_FILE" ]; then
    echo "FATAL: $UUID_STATE_FILE is a symbolic link. Refusing unsafe UUID configuration." >&2
    exit 1
  fi
  if [ -f "$UUID_STATE_FILE" ]; then
    local file_uuid
    file_uuid=$(tr -d '[:space:]' < "$UUID_STATE_FILE")
    if [ -z "$file_uuid" ]; then
      echo "FATAL: $UUID_STATE_FILE is empty." >&2
      exit 1
    fi
    printf '%s' "$file_uuid"
    return 0
  fi
  printf '%s' "$DEFAULT_EXPECTED_UUID"
}

echo "Verifying persistent storage mount at ${DATA_DIR}..."
if [ -L "$DATA_DIR" ] || [ ! -d "$DATA_DIR" ]; then
  echo "FATAL: ${DATA_DIR} is missing, not a directory, or is a symbolic link." >&2
  exit 1
fi

if ! mountpoint -q "$DATA_DIR"; then
  echo "FATAL: ${DATA_DIR} is not mounted! Refusing to start PostgreSQL to protect against root disk pollution." >&2
  exit 1
fi

DATA_SRC=$(findmnt -n -o SOURCE "$DATA_DIR" 2>/dev/null || true)
DATA_FSTYPE=$(findmnt -n -o FSTYPE "$DATA_DIR" 2>/dev/null || true)
if [ -z "$DATA_SRC" ] || [ "$DATA_FSTYPE" != "xfs" ]; then
  echo "FATAL: ${DATA_DIR} must be an active xfs mount (detected source='${DATA_SRC:-unknown}', fstype='${DATA_FSTYPE:-unknown}')." >&2
  exit 1
fi

BLK_TYPE=$(blkid -s TYPE -o value "$DATA_SRC" 2>/dev/null || true)
BLK_LABEL=$(blkid -s LABEL -o value "$DATA_SRC" 2>/dev/null || true)
BLK_UUID=$(blkid -s UUID -o value "$DATA_SRC" 2>/dev/null || true)

if [ "$BLK_TYPE" != "xfs" ]; then
  echo "FATAL: Backing device ${DATA_SRC} has filesystem type '${BLK_TYPE:-unknown}' (expected 'xfs')." >&2
  exit 1
fi
if [ "$BLK_LABEL" != "ZYVEN_DATA" ]; then
  echo "FATAL: Backing device ${DATA_SRC} has label '${BLK_LABEL:-unknown}' (expected 'ZYVEN_DATA')." >&2
  exit 1
fi
if [ -z "$BLK_UUID" ]; then
  echo "FATAL: Failed to determine filesystem UUID for ${DATA_SRC}." >&2
  exit 1
fi

EXPECTED_DATA_UUID=$(resolve_expected_data_uuid)
if [ "$BLK_UUID" != "$EXPECTED_DATA_UUID" ]; then
  echo "FATAL: Mounted EBS UUID '${BLK_UUID}' does not match expected UUID '${EXPECTED_DATA_UUID}'." >&2
  exit 1
fi

if [ -f "$FSTAB_FILE" ]; then
  FSTAB_SRC=$(awk -v mnt="$DATA_DIR" '$1 !~ /^#/ && $2 == mnt { print $1 }' "$FSTAB_FILE" | tail -n 1 || true)
  if [ -n "$FSTAB_SRC" ] && [ "$FSTAB_SRC" != "UUID=${BLK_UUID}" ] && [ "$FSTAB_SRC" != "/dev/disk/by-uuid/${BLK_UUID}" ]; then
    echo "FATAL: ${FSTAB_FILE} entry '${FSTAB_SRC}' for ${DATA_DIR} does not match mounted UUID 'UUID=${BLK_UUID}'." >&2
    exit 1
  fi
fi

if [ -L "$PG_DATA_DIR" ] || [ ! -d "$PG_DATA_DIR" ]; then
  echo "FATAL: ${PG_DATA_DIR} is missing, not a directory, or is a symbolic link." >&2
  exit 1
fi

PG_DIR_META=$(stat -c '%u:%g %a' "$PG_DATA_DIR" 2>/dev/null || true)
PG_DIR_OWNER="${PG_DIR_META%% *}"
PG_DIR_MODE="${PG_DIR_META#* }"
if [ "$PG_DIR_OWNER" != "70:70" ] || [ "$PG_DIR_MODE" != "700" ]; then
  echo "FATAL: ${PG_DATA_DIR} has unexpected owner/mode '${PG_DIR_META:-unknown}' (expected '70:70 700')." >&2
  exit 1
fi

if [ -L "${DATA_DIR}/.zyven_ebs_mounted" ] || [ ! -f "${DATA_DIR}/.zyven_ebs_mounted" ] || \
   [ -L "${PG_DATA_DIR}/.zyven_ebs_mounted" ] || [ ! -f "${PG_DATA_DIR}/.zyven_ebs_mounted" ]; then
  echo "FATAL: Mandatory EBS mount sentinel file(s) missing or unsafe under ${DATA_DIR}." >&2
  exit 1
fi

echo "Verified persistent XFS volume (${DATA_SRC}, label=${BLK_LABEL}, uuid=${BLK_UUID})."

# Vault directory & temporary SSM JSON file setup (root-only tmpfs)
if [ -L "$VAULT_DIR" ]; then
  echo "FATAL: $VAULT_DIR is a symbolic link. Unsafe symlinks are forbidden." >&2
  exit 1
fi

if [ -e "$VAULT_DIR" ] && [ ! -d "$VAULT_DIR" ]; then
  echo "FATAL: $VAULT_DIR exists and is not a directory." >&2
  exit 1
fi

if [ ! -d "$VAULT_DIR" ]; then
  mkdir -p -m 700 "$VAULT_DIR"
fi

chown root:root "$VAULT_DIR"
chmod 700 "$VAULT_DIR"

VAULT_RECREATED=0
if ! mountpoint -q "$VAULT_DIR"; then
  mount -t tmpfs -o size=16m,mode=700,noexec,nosuid,nodev tmpfs "$VAULT_DIR"
  VAULT_RECREATED=1
fi
if [ ! -e "$TOKEN_FILE" ]; then
  VAULT_RECREATED=1
fi

VAULT_FSTYPE=$(findmnt -n -o FSTYPE "$VAULT_DIR" 2>/dev/null || true)
if [ "$VAULT_FSTYPE" != "tmpfs" ]; then
  echo "FATAL: $VAULT_DIR is not backed by tmpfs (detected: '${VAULT_FSTYPE:-unknown}')." >&2
  exit 1
fi

chown root:root "$VAULT_DIR"
chmod 700 "$VAULT_DIR"

VAULT_META=$(stat -c '%u:%g %a' "$VAULT_DIR" 2>/dev/null || true)
if [ "$VAULT_META" != "0:0 700" ]; then
  echo "FATAL: $VAULT_DIR has unexpected owner/mode '${VAULT_META:-unknown}' (expected '0:0 700')." >&2
  exit 1
fi

SSM_JSON_FILE=$(umask 077 && mktemp "${VAULT_DIR}/.ssm-params.XXXXXX.json")
chown root:root "$SSM_JSON_FILE"
chmod 600 "$SSM_JSON_FILE"

TARGET_VOL_JSON_FILE=$(umask 077 && mktemp "${VAULT_DIR}/.ssm-vol.XXXXXX.json")
chown root:root "$TARGET_VOL_JSON_FILE"
chmod 600 "$TARGET_VOL_JSON_FILE"

echo "Fetching SSM parameters from ${PARAM_PATH}..."
if ! aws ssm get-parameters-by-path \
  --path "$PARAM_PATH" \
  --with-decryption \
  --region "$REGION" \
  --output json > "$SSM_JSON_FILE"; then
  echo "FATAL: Failed to retrieve SSM parameters from ${PARAM_PATH}." >&2
  exit 1
fi

if ! aws ssm get-parameter \
  --name "${PARAM_PATH}/DATA_VOLUME_ID" \
  --region "$REGION" \
  --output json > "$TARGET_VOL_JSON_FILE"; then
  echo "FATAL: Failed to retrieve ${PARAM_PATH}/DATA_VOLUME_ID from SSM." >&2
  exit 1
fi

ensure_safe_target_file "$TOKEN_FILE"
ensure_safe_target_file "$ENV_FILE"

SSM_META=$(
  SSM_JSON_PATH="$SSM_JSON_FILE" \
  VOL_JSON_PATH="$TARGET_VOL_JSON_FILE" \
  PARAM_PATH_VAL="$PARAM_PATH" \
  TOKEN_OUT_PATH="$TOKEN_FILE" \
  ENV_OUT_PATH="$ENV_FILE" \
  TUNNEL_GID="$CLOUDFLARED_GID" \
  python3 - <<'PY'
import hmac
import json
import os
import re
import sys
from urllib.parse import unquote, urlsplit

ALLOWED_VARS = [
    "DATABASE_URL",
    "POSTGRES_PASSWORD",
    "POSTGRES_USER",
    "POSTGRES_DB",
    "JWT_SECRET",
    "CLOUDFLARE_TUNNEL_TOKEN",
    "DATA_VOLUME_ID",
    "APP_TAG",
    "MIGRATOR_TAG",
    "RAZORPAY_KEY_ID",
    "RAZORPAY_KEY_SECRET",
    "RAZORPAY_WEBHOOK_SECRET",
    "BACKUP_ENCRYPTION_KEY",
    "BACKUP_S3_ACCESS_KEY",
    "BACKUP_S3_SECRET_KEY",
    "BACKUP_R2_ENDPOINT",
]
ALLOWED_SET = set(ALLOWED_VARS)
MANDATORY_VARS = [
    "DATABASE_URL",
    "POSTGRES_PASSWORD",
    "JWT_SECRET",
    "DATA_VOLUME_ID",
    "CLOUDFLARE_TUNNEL_TOKEN",
]
VAR_NAME_RE = re.compile(r"^[A-Z0-9_]+$")
VOL_ID_RE = re.compile(r"^vol-[0-9a-f]{8,17}$")


def fail(msg: str) -> None:
    sys.stderr.write(f"FATAL: {msg}\n")
    sys.exit(1)


def serialize_compose_var(key: str, val: str) -> str:
    if "'" in val:
        esc = val.replace("\\", "\\\\").replace('"', '\\"').replace("$", "\\$")
        return f'{key}="{esc}"\n'
    return f"{key}='{val}'\n"


def write_secret_file(path: str, content: str, gid: int, mode: int) -> None:
    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(path, flags, 0o600)
    try:
        if os.geteuid() == 0:
            os.fchown(fd, 0, 0)
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8", closefd=False) as fh:
            fh.write(content)
            fh.flush()
            os.fsync(fh.fileno())
        if os.geteuid() == 0:
            os.fchown(fd, 0, gid)
        os.fchmod(fd, mode)
    finally:
        os.close(fd)


def main() -> None:
    ssm_json_path = os.environ["SSM_JSON_PATH"]
    vol_json_path = os.environ["VOL_JSON_PATH"]
    param_path = os.environ["PARAM_PATH_VAL"].rstrip("/")
    token_out_path = os.environ["TOKEN_OUT_PATH"]
    env_out_path = os.environ["ENV_OUT_PATH"]
    tunnel_gid = int(os.environ["TUNNEL_GID"])

    try:
        with open(ssm_json_path, "r", encoding="utf-8") as fh:
            payload = json.load(fh)
    except Exception:
        fail("Failed to parse JSON response from SSM get-parameters-by-path.")

    if not isinstance(payload, dict):
        fail("Malformed SSM JSON response: top-level JSON value must be an object.")

    if payload.get("NextToken"):
        fail("SSM get-parameters-by-path response was unexpectedly truncated (NextToken present).")

    raw_params = payload.get("Parameters")
    if not isinstance(raw_params, list):
        fail("Malformed SSM JSON response: missing or invalid 'Parameters' array.")

    if len(raw_params) == 0:
        fail(f"SSM Parameter Store returned 0 parameters under {param_path}.")

    parsed_params: dict[str, str] = {}

    for idx, entry in enumerate(raw_params):
        if not isinstance(entry, dict):
            fail(f"Malformed SSM parameter entry at index {idx}.")

        name = entry.get("Name")
        value = entry.get("Value")

        if not isinstance(name, str) or not name:
            fail(f"Missing or invalid parameter Name at index {idx}.")

        if not isinstance(value, str):
            fail("Malformed SSM parameter Value: expected string.")

        expected_prefix = param_path + "/"
        if not name.startswith(expected_prefix):
            fail(f"Unexpected parameter path prefix for '{name}'.")

        var_name = name[len(expected_prefix):]
        if "/" in var_name or not VAR_NAME_RE.match(var_name):
            fail(f"Malformed parameter name '{var_name}' received from SSM.")

        if var_name not in ALLOWED_SET:
            fail(f"Unauthorized parameter '{var_name}' not in allowed production inventory.")

        if var_name in parsed_params:
            fail(f"Duplicate parameter name '{var_name}' received from SSM.")

        if value == "":
            fail(f"Parameter '{var_name}' has an empty value in SSM.")

        if "\n" in value or "\r" in value:
            fail(f"Parameter '{var_name}' contains invalid newline characters.")

        parsed_params[var_name] = value

    if len(parsed_params) == 0:
        fail("No valid parameters were parsed from SSM response.")

    for req in MANDATORY_VARS:
        if req not in parsed_params or parsed_params[req] == "":
            fail(f"Mandatory parameter {req} is missing or empty.")

    data_vol_id = parsed_params["DATA_VOLUME_ID"]
    if not VOL_ID_RE.match(data_vol_id):
        fail("DATA_VOLUME_ID format is invalid. Expected ^vol-[0-9a-f]{8,17}$.")

    try:
        with open(vol_json_path, "r", encoding="utf-8") as fh:
            vol_payload = json.load(fh)
        vol_param = vol_payload.get("Parameter")
        target_vol_id = vol_param.get("Value") if isinstance(vol_param, dict) else None
    except Exception:
        fail(f"Failed to parse JSON response for {param_path}/DATA_VOLUME_ID.")

    if not isinstance(target_vol_id, str) or not target_vol_id or data_vol_id != target_vol_id:
        fail("DATA_VOLUME_ID parameter consistency check failed against SSM get-parameter.")

    pg_pass = parsed_params["POSTGRES_PASSWORD"]
    if len(pg_pass) < 16:
        fail("POSTGRES_PASSWORD does not meet minimum complexity requirements (must be >= 16 characters).")

    jwt_secret = parsed_params["JWT_SECRET"]
    if len(jwt_secret) < 32 or jwt_secret == "zyven-production-fallback-key-2026":
        fail("JWT_SECRET does not meet production security requirements (must be >= 32 characters and not the fallback key).")

    tunnel_token = parsed_params["CLOUDFLARE_TUNNEL_TOKEN"]
    if any(ch.isspace() for ch in tunnel_token):
        fail("CLOUDFLARE_TUNNEL_TOKEN contains invalid whitespace characters.")

    exp_user = parsed_params.get("POSTGRES_USER", "zyven_app")
    exp_name = parsed_params.get("POSTGRES_DB", "zyven_prod")
    db_url = parsed_params["DATABASE_URL"]

    try:
        if any(ch.isspace() for ch in db_url):
            fail("DATABASE_URL failed parsing or validation against POSTGRES_USER/POSTGRES_PASSWORD/POSTGRES_DB on db:5432.")
        parsed = urlsplit(db_url)
        if parsed.scheme != "postgresql" or parsed.hostname != "db" or parsed.port != 5432:
            fail("DATABASE_URL failed parsing or validation against POSTGRES_USER/POSTGRES_PASSWORD/POSTGRES_DB on db:5432.")
        if parsed.fragment != "" or parsed.query != "":
            fail("DATABASE_URL failed parsing or validation against POSTGRES_USER/POSTGRES_PASSWORD/POSTGRES_DB on db:5432.")
        if parsed.username is None or unquote(parsed.username) != exp_user:
            fail("DATABASE_URL failed parsing or validation against POSTGRES_USER/POSTGRES_PASSWORD/POSTGRES_DB on db:5432.")
        if not parsed.path.startswith("/"):
            fail("DATABASE_URL failed parsing or validation against POSTGRES_USER/POSTGRES_PASSWORD/POSTGRES_DB on db:5432.")
        raw_db = parsed.path[1:]
        if not raw_db or "/" in raw_db or unquote(raw_db) != exp_name:
            fail("DATABASE_URL failed parsing or validation against POSTGRES_USER/POSTGRES_PASSWORD/POSTGRES_DB on db:5432.")
        if parsed.password is None or not hmac.compare_digest(unquote(parsed.password), pg_pass):
            fail("DATABASE_URL failed parsing or validation against POSTGRES_USER/POSTGRES_PASSWORD/POSTGRES_DB on db:5432.")
    except SystemExit:
        raise
    except Exception:
        fail("DATABASE_URL failed parsing or validation against POSTGRES_USER/POSTGRES_PASSWORD/POSTGRES_DB on db:5432.")

    write_secret_file(token_out_path, tunnel_token, tunnel_gid, 0o440)

    env_lines = [
        serialize_compose_var(k, parsed_params[k])
        for k in ALLOWED_VARS
        if k in parsed_params and parsed_params[k] != ""
    ]
    write_secret_file(env_out_path, "".join(env_lines), 0, 0o600)

    rzp_id = parsed_params.get("RAZORPAY_KEY_ID", "").strip()
    rzp_secret = parsed_params.get("RAZORPAY_KEY_SECRET", "").strip()
    rzp_webhook = parsed_params.get("RAZORPAY_WEBHOOK_SECRET", "").strip()
    if (
        not rzp_id
        or not rzp_secret
        or "placeholder" in rzp_id.lower()
        or "placeholder" in rzp_secret.lower()
    ):
        rzp_status = "unavailable"
    elif not rzp_webhook:
        rzp_status = "webhook_missing"
    else:
        rzp_status = "configured"

    sys.stdout.write(f"{len(parsed_params)}|{data_vol_id}|{rzp_status}")


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception:
        fail("Unexpected error during SSM parameter validation.")
PY
)

rm -f "$SSM_JSON_FILE" "$TARGET_VOL_JSON_FILE"
SSM_JSON_FILE=""
TARGET_VOL_JSON_FILE=""

IFS='|' read -r PARAM_COUNT VERIFIED_VOL_ID RAZORPAY_STATUS <<< "$SSM_META"

if [[ ! "$PARAM_COUNT" =~ ^[0-9]+$ ]] || [ "$PARAM_COUNT" -eq 0 ]; then
  echo "FATAL: Parameter validation failed to return a valid parameter count." >&2
  exit 1
fi
if [[ ! "$VERIFIED_VOL_ID" =~ ^vol-[0-9a-f]{8,17}$ ]]; then
  echo "FATAL: Parameter validation failed to return a valid DATA_VOLUME_ID." >&2
  exit 1
fi

# Verify mounted EBS backing device identity against SSM DATA_VOLUME_ID when on NVMe
PKNAME=$(lsblk -no PKNAME "$DATA_SRC" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)
BASE_DEV="${PKNAME:-$(basename "$DATA_SRC")}"
EXPECTED_SERIAL=$(printf '%s' "$VERIFIED_VOL_ID" | tr -d '-')
SYS_SERIAL_FILE="${SYS_BLOCK_DIR}/${BASE_DEV}/device/serial"
EBS_ID_CHECKED=0
EBS_ID_MATCHED=0

if [ -f "$SYS_SERIAL_FILE" ]; then
  EBS_ID_CHECKED=1
  ACTUAL_SERIAL=$(tr -d '[:space:]' < "$SYS_SERIAL_FILE" || true)
  if [ "$ACTUAL_SERIAL" = "$EXPECTED_SERIAL" ]; then
    EBS_ID_MATCHED=1
  fi
fi
if [ -x "$EBSNVME_BIN" ]; then
  EBS_ID_CHECKED=1
  ACTUAL_VOL_ID=$("$EBSNVME_BIN" -v "$DATA_SRC" 2>/dev/null | tr -d '[:space:]' || true)
  if [ "$ACTUAL_VOL_ID" = "$VERIFIED_VOL_ID" ]; then
    EBS_ID_MATCHED=1
  fi
fi
if [[ "$BASE_DEV" == nvme* ]] && { [ "$EBS_ID_CHECKED" -eq 0 ] || [ "$EBS_ID_MATCHED" -eq 0 ]; }; then
  echo "FATAL: Mounted NVMe device ${DATA_SRC} does not match SSM DATA_VOLUME_ID (${VERIFIED_VOL_ID})." >&2
  exit 1
fi

chown "root:${CLOUDFLARED_GID}" "$TOKEN_FILE"
chmod 440 "$TOKEN_FILE"
verify_secret_file "$TOKEN_FILE" "Cloudflare tunnel token file" "0:${CLOUDFLARED_GID}" "440"

chown root:root "$ENV_FILE"
chmod 600 "$ENV_FILE"
verify_secret_file "$ENV_FILE" "Environment file" "0:0" "600"
echo "Configuration pre-flight validation PASSED ($PARAM_COUNT parameters verified)."
if [ "$RAZORPAY_STATUS" = "unavailable" ]; then
  echo "WARNING: Razorpay credentials (RAZORPAY_KEY_ID / RAZORPAY_KEY_SECRET) are missing or placeholders; payment functionality is unavailable until configured in SSM."
elif [ "$RAZORPAY_STATUS" = "webhook_missing" ]; then
  echo "WARNING: RAZORPAY_WEBHOOK_SECRET is not configured in SSM; Razorpay webhook verification will use RAZORPAY_KEY_SECRET if configured."
else
  echo "Razorpay payment credentials verified present."
fi

if [ -L "$COMPOSE_FILE" ] || [ ! -f "$COMPOSE_FILE" ]; then
  echo "FATAL: Production Compose file missing or unsafe at $COMPOSE_FILE." >&2
  exit 1
fi

verify_secret_file "$TOKEN_FILE" "Cloudflare tunnel token file" "0:${CLOUDFLARED_GID}" "440"
verify_secret_file "$ENV_FILE" "Environment file" "0:0" "600"

# Use ephemeral DOCKER_CONFIG inside tmpfs so ECR credentials never persist on disk
DOCKER_CONFIG_TMP=$(umask 077 && mktemp -d "${VAULT_DIR}/.docker-auth.XXXXXX")
chown root:root "$DOCKER_CONFIG_TMP"
chmod 700 "$DOCKER_CONFIG_TMP"

cat <<'DOCKCFG' > "${DOCKER_CONFIG_TMP}/config.json"
{
  "cliPluginsExtraDirs": [
    "/usr/local/lib/docker/cli-plugins",
    "/root/.docker/cli-plugins"
  ]
}
DOCKCFG
chown root:root "${DOCKER_CONFIG_TMP}/config.json"
chmod 600 "${DOCKER_CONFIG_TMP}/config.json"
export DOCKER_CONFIG="$DOCKER_CONFIG_TMP"

if ! docker compose version >/dev/null 2>&1; then
  echo "FATAL: Docker Compose v2 plugin is not available." >&2
  exit 1
fi

echo "Authenticating ephemerally with AWS ECR (${REGISTRY})..."
if ! aws ecr get-login-password --region "$REGION" | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null; then
  echo "FATAL: Docker login to AWS ECR failed." >&2
  exit 1
fi

echo "Pulling immutable ZYVEN service images..."
docker compose -p "$COMPOSE_PROJECT" --env-file "$ENV_FILE" -f "$COMPOSE_FILE" pull

docker logout "$REGISTRY" >/dev/null 2>&1 || true
rm -rf "$DOCKER_CONFIG_TMP"
DOCKER_CONFIG_TMP=""
unset DOCKER_CONFIG

echo "Verifying pulled image digests and architectures (required: @sha256 digest + arm64)..."
if ! ENV_FILE_PATH="$ENV_FILE" \
     COMPOSE_FILE_PATH="$COMPOSE_FILE" \
     COMPOSE_PROJECT_NAME="$COMPOSE_PROJECT" \
     python3 - <<'ARCH_PY'
import json
import os
import subprocess
import sys

REQUIRED_SERVICES = ("db", "migrate", "app", "tunnel")
EXPECTED_ARCH = "arm64"


def fail(msg: str) -> None:
    sys.stderr.write(f"FATAL: {msg}\n")
    sys.exit(1)


def main() -> None:
    env_file = os.environ["ENV_FILE_PATH"]
    compose_file = os.environ["COMPOSE_FILE_PATH"]
    compose_project = os.environ["COMPOSE_PROJECT_NAME"]

    try:
        cfg_res = subprocess.run(
            [
                "docker", "compose",
                "-p", compose_project,
                "--env-file", env_file,
                "-f", compose_file,
                "config", "--format", "json",
            ],
            capture_output=True,
            text=True,
        )
    except Exception:
        fail("Failed to execute Docker Compose config for architecture verification.")

    if cfg_res.returncode != 0:
        fail("Docker Compose config resolution failed during architecture verification.")

    try:
        cfg = json.loads(cfg_res.stdout)
    except Exception:
        fail("Failed to parse Docker Compose JSON configuration.")

    services = cfg.get("services") if isinstance(cfg, dict) else None
    if not isinstance(services, dict):
        fail("Docker Compose JSON missing 'services' map.")

    for svc in REQUIRED_SERVICES:
        svc_cfg = services.get(svc)
        if not isinstance(svc_cfg, dict):
            fail(f"Required Compose service '{svc}' is missing from configuration.")

        image_ref = svc_cfg.get("image")
        if not isinstance(image_ref, str) or not image_ref.strip():
            fail(f"Service '{svc}' does not define a valid image reference.")
        image_ref = image_ref.strip()

        if "@sha256:" not in image_ref:
            fail(f"Service '{svc}' image ({image_ref}) is not pinned to an immutable @sha256 digest.")

        try:
            insp = subprocess.run(
                ["docker", "image", "inspect", "--format", "{{.Architecture}}", image_ref],
                capture_output=True,
                text=True,
            )
        except Exception:
            fail(f"Failed to execute docker image inspect for service '{svc}' ({image_ref}).")

        if insp.returncode != 0:
            fail(f"Docker image inspect failed or image missing for service '{svc}' ({image_ref}).")

        arch = insp.stdout.strip()
        if not arch:
            fail(f"Docker image inspect returned empty architecture for service '{svc}' ({image_ref}).")

        if arch != EXPECTED_ARCH:
            fail(
                f"Service '{svc}' image ({image_ref}) has unsupported architecture '{arch}' "
                f"(expected '{EXPECTED_ARCH}')."
            )

        print(f"Verified image digest and architecture for '{svc}' ({image_ref}): {arch}")


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception:
        fail("Unexpected error during pulled image architecture verification.")
ARCH_PY
then
  exit 1
fi

POLL_INTERVAL="${ZYVEN_POLL_INTERVAL:-2}"

inspect_state() {
  local container_ref="$1"
  docker inspect --format '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}|{{.State.ExitCode}}|{{.RestartCount}}' "$container_ref" 2>/dev/null || true
}

wait_for_healthy() {
  local container_name="$1"
  local timeout_sec="$2"
  local elapsed=0
  local state status health exit_code restarts

  while [ "$elapsed" -le "$timeout_sec" ]; do
    state=$(inspect_state "$container_name")
    if [ -n "$state" ]; then
      IFS='|' read -r status health exit_code restarts <<< "$state"
      if [ "$status" = "running" ] && [ "$health" = "healthy" ]; then
        echo "Service container '${container_name}' is running and healthy."
        return 0
      fi
      if [ "$health" = "unhealthy" ] || [ "$status" = "exited" ] || [ "$status" = "dead" ]; then
        echo "FATAL: Container '${container_name}' failed health check (status=${status}, health=${health}, exit=${exit_code})." >&2
        return 1
      fi
    fi
    sleep "$POLL_INTERVAL"
    elapsed=$((elapsed + POLL_INTERVAL))
  done

  echo "FATAL: Timed out after ${timeout_sec}s waiting for '${container_name}' to become healthy." >&2
  return 1
}

echo "Starting database service (db)..."
docker compose -p "$COMPOSE_PROJECT" --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up --no-deps -d db
wait_for_healthy "zyven-db" "${ZYVEN_DB_WAIT_SECONDS:-90}"

echo "Running Prisma database migrations (migrate)..."
docker compose -p "$COMPOSE_PROJECT" --env-file "$ENV_FILE" -f "$COMPOSE_FILE" rm -f migrate >/dev/null 2>&1 || true
if ! docker compose -p "$COMPOSE_PROJECT" --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up --no-deps --exit-code-from migrate migrate; then
  echo "FATAL: Prisma migration job failed." >&2
  exit 1
fi

MIGRATE_CID=$(docker compose -p "$COMPOSE_PROJECT" --env-file "$ENV_FILE" -f "$COMPOSE_FILE" ps -a -q migrate | head -n 1 || true)
if [ -z "$MIGRATE_CID" ]; then
  echo "FATAL: Failed to resolve migrate container after migration execution." >&2
  exit 1
fi
MIGRATE_STATE=$(inspect_state "$MIGRATE_CID")
IFS='|' read -r M_STATUS _M_HEALTH M_EXIT _M_RESTARTS <<< "$MIGRATE_STATE"
if [ "$M_STATUS" != "exited" ] || [ "$M_EXIT" != "0" ]; then
  echo "FATAL: Migration container verification failed (status=${M_STATUS:-unknown}, exit=${M_EXIT:-unknown})." >&2
  exit 1
fi
echo "Verified migration container completed cleanly (status=${M_STATUS}, exit=${M_EXIT})."

echo "Starting application service (app)..."
docker compose -p "$COMPOSE_PROJECT" --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d --no-deps --remove-orphans app
wait_for_healthy "zyven-app" "${ZYVEN_APP_WAIT_SECONDS:-120}"

echo "Starting Cloudflare tunnel service (tunnel)..."
if [ "$VAULT_RECREATED" -eq 1 ]; then
  docker compose -p "$COMPOSE_PROJECT" --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d --no-deps --force-recreate --remove-orphans tunnel
else
  docker compose -p "$COMPOSE_PROJECT" --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d --no-deps --remove-orphans tunnel
fi

TUNNEL_ELAPSED=0
TUNNEL_WAIT="${ZYVEN_TUNNEL_WAIT_SECONDS:-20}"
TUNNEL_STABLE_REQUIRED="${ZYVEN_TUNNEL_STABLE_CHECKS:-3}"
TUNNEL_STABLE_COUNT=0
INITIAL_RESTARTS=""
while [ "$TUNNEL_ELAPSED" -le "$TUNNEL_WAIT" ]; do
  T_STATE=$(inspect_state "zyven-tunnel")
  if [ -n "$T_STATE" ]; then
    IFS='|' read -r T_STATUS _T_HEALTH T_EXIT T_RESTARTS <<< "$T_STATE"
    if [ -z "$INITIAL_RESTARTS" ]; then
      INITIAL_RESTARTS="$T_RESTARTS"
    fi
    if [ "$T_STATUS" = "running" ] && [ "$T_RESTARTS" = "$INITIAL_RESTARTS" ]; then
      TUNNEL_STABLE_COUNT=$((TUNNEL_STABLE_COUNT + 1))
      if [ "$TUNNEL_STABLE_COUNT" -ge "$TUNNEL_STABLE_REQUIRED" ]; then
        echo "Verified service container 'zyven-tunnel' is running stably (restarts=${T_RESTARTS})."
        break
      fi
    elif [ "$T_STATUS" = "exited" ] || [ "$T_STATUS" = "dead" ] || [ "$T_STATUS" = "restarting" ] || [ "$T_RESTARTS" != "$INITIAL_RESTARTS" ]; then
      echo "FATAL: Container 'zyven-tunnel' failed to stay up cleanly (status=${T_STATUS}, exit=${T_EXIT}, restarts=${T_RESTARTS})." >&2
      exit 1
    fi
  fi
  sleep "$POLL_INTERVAL"
  TUNNEL_ELAPSED=$((TUNNEL_ELAPSED + POLL_INTERVAL))
done

if [ "$TUNNEL_STABLE_COUNT" -lt "$TUNNEL_STABLE_REQUIRED" ]; then
  echo "FATAL: Timed out verifying stable startup of 'zyven-tunnel'." >&2
  exit 1
fi

echo "ZYVEN stack deployed and verified healthy (db=healthy, migrate=exited(0), app=healthy, tunnel=running)."
