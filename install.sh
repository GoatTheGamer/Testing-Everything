#!/usr/bin/env bash
# Miracle Cloud installer. No Docker, systemd, systemctl or KVM required.
# Safe to run again: existing database, instances, .env secrets and admin credentials are preserved.
set -Eeuo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$APP_DIR"

DRY_RUN=0
PORT_ARG=""
SKIP_TEMPLATES="${SKIP_TEMPLATE_PREPARE:-0}"
PROOT_URL="https://github.com/proot-me/proot/releases/download/v5.5.0/proot"
PROOT_SHA256="db185300a9daabbce86aca7632d8c7fdc4249f6f153171954013b70c5f491ec0"
COMPLETED=()
SKIPPED=()
WARNINGS=()

usage() {
  cat <<'EOF'
Miracle Cloud installer

Usage: bash install.sh [options]

Options:
  --port <port>       Listen port (default: existing .env PORT, else 7777 if free)
  --skip-templates    Do not download/prepare Ubuntu templates now
  --dry-run           Check prerequisites and print the plan without changing files
  -h, --help          Show this help

Environment:
  BOOTSTRAP_ADMIN_USERNAME   Bootstrap super-admin username (default: adminuser-admin)
  BOOTSTRAP_ADMIN_PASSWORD   Required on first install (10+ characters). Never stored in plaintext.
  BOOTSTRAP_ADMIN_EMAIL      Bootstrap email (default: admin@miracle.local)
  MC_PORT                    Alternative way to set the port
  MC_STORAGE_ROOT            Storage directory (default: ./storage)
  MC_PREPARE_TEMPLATES       Comma-separated template ids (default: ubuntu-24.04,ubuntu-22.04)
  SKIP_TEMPLATE_PREPARE=1    Same as --skip-templates
  MC_NO_DEDICATED_USER=1     When run as root, do not create/use the "miracle" system account

Example first install:
  BOOTSTRAP_ADMIN_USERNAME=adminuser-admin BOOTSTRAP_ADMIN_PASSWORD='choose-a-strong-password' bash install.sh
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --port) [ "$#" -ge 2 ] || { echo "ERROR: --port needs a value" >&2; exit 2; }; PORT_ARG="$2"; shift 2 ;;
    --port=*) PORT_ARG="${1#*=}"; shift ;;
    --skip-templates) SKIP_TEMPLATES=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

log()  { printf '[miracle-cloud] %s\n' "$*"; }
warn() { printf '[miracle-cloud] WARNING: %s\n' "$*" >&2; WARNINGS+=("$*"); }
die()  { printf '[miracle-cloud] ERROR: %s\n' "$1" >&2; exit "${2:-1}"; }
trap 'printf "[miracle-cloud] ERROR: installation stopped at line %s. No existing data was deleted.\n" "$LINENO" >&2' ERR

env_get() {
  [ -f "$APP_DIR/.env" ] || return 0
  KEY="$1" ENV_FILE="$APP_DIR/.env" node -e '
    const fs = require("fs");
    const lines = fs.readFileSync(process.env.ENV_FILE, "utf8").split(/\r?\n/);
    const line = [...lines].reverse().find((l) => l.startsWith(process.env.KEY + "="));
    if (!line) process.exit(0);
    let v = line.slice(process.env.KEY.length + 1).trim();
    if ((v.startsWith("\"") && v.endsWith("\"")) || (v.startsWith("\x27") && v.endsWith("\x27"))) v = v.slice(1, -1);
    process.stdout.write(v);
  ' 2>/dev/null || true
}

upsert_env() {
  KEY="$1" VAL="$2" ENV_FILE="$APP_DIR/.env" node -e '
    const fs = require("fs");
    const file = process.env.ENV_FILE, key = process.env.KEY, val = process.env.VAL;
    let lines = fs.existsSync(file) ? fs.readFileSync(file, "utf8").split(/\r?\n/) : [];
    lines = lines.filter((l) => l.trim() !== "" && !l.startsWith(key + "="));
    lines.push(key + "=" + (/[\s#"\\]/.test(val) ? JSON.stringify(val) : val));
    fs.writeFileSync(file, lines.join("\n") + "\n", { mode: 0o600 });
    fs.chmodSync(file, 0o600);
  '
}

port_in_use() {
  node -e '
    const net = require("net"); const s = net.createServer();
    s.once("error", () => process.exit(0));
    s.listen(Number(process.argv[1]), "0.0.0.0", () => s.close(() => process.exit(1)));
  ' "$1"
}

# ---------- 1. Platform and prerequisites ----------
[ "$(uname -s)" = "Linux" ] || die "Miracle Cloud targets Linux hosts. Detected: $(uname -s)" 2
[ -r /etc/os-release ] && . /etc/os-release
OS_NAME="${PRETTY_NAME:-Unknown Linux}"
ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64) ;;
  *) die "Unsupported architecture: $ARCH. Bundled Ubuntu templates and the static proot binary target x86_64." 2 ;;
esac
log "Host: $OS_NAME · $ARCH"

command -v node >/dev/null 2>&1 || die "Node.js 20 or newer is required. Install Node.js and rerun." 2
command -v npm >/dev/null 2>&1 || die "npm is required. Install npm and rerun." 2
NODE_MAJOR="$(node -p "process.versions.node.split('.')[0]")"
[ "$NODE_MAJOR" -ge 20 ] || die "Node.js 20 or newer is required. Found $(node -v)." 2
command -v curl >/dev/null 2>&1 || die "curl is required to download the static proot runtime." 2
command -v tar >/dev/null 2>&1 || die "tar is required to unpack templates." 2
log "Node.js $(node -v) · npm $(npm -v)"

# ---------- 2. PM2 availability ----------
PM2_BIN="$(command -v pm2 || true)"
if [ "$DRY_RUN" -eq 0 ]; then
  if [ -z "$PM2_BIN" ]; then
    log "PM2 not found. Installing PM2..."
    if npm install -g pm2 --no-audit --no-fund >/tmp/miracle-cloud-pm2-install.log 2>&1; then PM2_BIN="$(command -v pm2 || true)"; fi
    if [ -z "$PM2_BIN" ]; then
      mkdir -p "$APP_DIR/.pm2-tools"
      if npm install --prefix "$APP_DIR/.pm2-tools" --no-audit --no-fund pm2 >/tmp/miracle-cloud-pm2-install.log 2>&1; then
        PM2_BIN="$APP_DIR/.pm2-tools/node_modules/.bin/pm2"
      fi
    fi
    if [ -z "$PM2_BIN" ] || [ ! -x "$PM2_BIN" ]; then
      die "PM2 could not be installed automatically. Install it with 'npm install -g pm2' and rerun." 2
    fi
    COMPLETED+=("PM2 installed")
  fi
  export PATH="$(dirname "$PM2_BIN"):$PATH"
  log "PM2: $("$PM2_BIN" --version 2>/dev/null | tail -1)"
else
  if [ -n "$PM2_BIN" ]; then log "PM2 detected: $PM2_BIN"; else log "PM2 not found (installer would install it)"; fi
fi

# ---------- 3. Resolve configuration and port ----------
EXISTING_PORT="$(env_get PORT || true)"
TARGET_PORT="${PORT_ARG:-${MC_PORT:-${EXISTING_PORT:-${PORT:-7777}}}}"
case "$TARGET_PORT" in ''|*[!0-9]*) die "Port must be a number between 1024 and 65535. Got: $TARGET_PORT" 2 ;; esac
[ "$TARGET_PORT" -ge 1024 ] && [ "$TARGET_PORT" -le 65535 ] || die "Port must be between 1024 and 65535. Got: $TARGET_PORT" 2
APP_NAME="${MC_PM2_APP_NAME:-$(env_get MC_PM2_APP_NAME || true)}"
APP_NAME="${APP_NAME:-miracle-cloud}"

if [ "$DRY_RUN" -eq 1 ]; then
  if port_in_use "$TARGET_PORT"; then warn "Port $TARGET_PORT is already in use. A real install would allow it only if PM2 app '$APP_NAME' is online, otherwise it would stop."; else log "Port $TARGET_PORT is free."; fi
  log "Dry run plan (no files changed):"
  echo "  1. Create storage directories (templates, instances, logs, backups, bin, database, tmp) with safe permissions"
  echo "  2. Create or update .env (backup existing .env, preserve SESSION_SECRET and database settings)"
  echo "  3. Download static proot v5.5.0 to storage/bin/proot and verify SHA-256"
  echo "  4. npm ci for backend and frontend, then build the frontend"
  echo "  5. Initialize SQLite and create the bootstrap super administrator if none exists"
  echo "  6. Prepare templates: ${MC_PREPARE_TEMPLATES:-ubuntu-24.04,ubuntu-22.04}$([ "$SKIP_TEMPLATES" = "1" ] && echo ' (skipped by option)')"
  echo "  7. Start/reload '$APP_NAME' with PM2 on port $TARGET_PORT, run pm2 save, verify /api/health"
  echo "Unsupported on this host: Docker, systemd, KVM are not used. QEMU TCG and SSHX are optional and reported only when installed."
  exit 0
fi

# ---------- 4. Dedicated application account when running as root ----------
RUN_USER=""
RUN_HOME=""
if [ "$(id -u)" -eq 0 ] && [ "${MC_NO_DEDICATED_USER:-0}" != "1" ]; then
  if command -v useradd >/dev/null 2>&1; then
    if ! id -u miracle >/dev/null 2>&1; then useradd --system --home-dir "$APP_DIR" --shell /usr/sbin/nologin miracle 2>/dev/null || true; fi
    if id -u miracle >/dev/null 2>&1; then RUN_USER="miracle"; RUN_HOME="$APP_DIR"; fi
  fi
  if [ -n "$RUN_USER" ]; then COMPLETED+=("Dedicated application account: miracle"); else SKIPPED+=("Dedicated application account (useradd unavailable)"); fi
fi
PM2_HOME_DIR="${PM2_HOME:-${RUN_HOME:-$HOME}/.pm2}"
run_as() {
  if [ -n "$RUN_USER" ]; then
    runuser -u "$RUN_USER" -- env HOME="$RUN_HOME" PATH="$PATH" PM2_HOME="$PM2_HOME_DIR" "$@"
  else
    env PM2_HOME="$PM2_HOME_DIR" "$@"
  fi
}

pm2_app_online() {
  "$PM2_BIN" jlist 2>/dev/null | APP_NAME="$APP_NAME" node -e '
    let s = ""; process.stdin.on("data", (d) => s += d).on("end", () => {
      try { const list = JSON.parse(s); const app = list.find((p) => p.name === process.env.APP_NAME); process.exit(app && app.pm2_env && app.pm2_env.status === "online" ? 0 : 1); }
      catch { process.exit(1); }
    });
  '
}

if port_in_use "$TARGET_PORT"; then
  if pm2_app_online; then
    log "Port $TARGET_PORT is held by the existing PM2 app '$APP_NAME'. It will be reloaded."
  else
    die "Port $TARGET_PORT is already in use by another process. Choose a free port with --port <port> or MC_PORT=<port>." 3
  fi
fi

# ---------- 5. Storage directories ----------
EXISTING_STORAGE="$(env_get MC_STORAGE_ROOT || true)"
STORAGE_ROOT="${MC_STORAGE_ROOT:-${EXISTING_STORAGE:-$APP_DIR/storage}}"
case "$STORAGE_ROOT" in /*) ;; *) STORAGE_ROOT="$APP_DIR/${STORAGE_ROOT#./}" ;; esac
EXISTING_DB="$(env_get MC_DB_PATH || true)"
DB_PATH="${MC_DB_PATH:-${EXISTING_DB:-$STORAGE_ROOT/database/miracle-cloud.db}}"
case "$DB_PATH" in /*) ;; *) DB_PATH="$APP_DIR/${DB_PATH#./}" ;; esac

mkdir -p "$STORAGE_ROOT/templates" "$STORAGE_ROOT/instances" "$STORAGE_ROOT/logs/instances" "$STORAGE_ROOT/backups" "$STORAGE_ROOT/bin" "$STORAGE_ROOT/database" "$STORAGE_ROOT/tmp"
chmod 750 "$STORAGE_ROOT" "$STORAGE_ROOT/templates" "$STORAGE_ROOT/instances" "$STORAGE_ROOT/logs" "$STORAGE_ROOT/logs/instances" "$STORAGE_ROOT/bin" "$STORAGE_ROOT/tmp"
chmod 700 "$STORAGE_ROOT/backups" "$STORAGE_ROOT/database"
COMPLETED+=("Storage directories ready at $STORAGE_ROOT")

# ---------- 6. Environment file ----------
if [ -f "$APP_DIR/.env" ]; then
  ENV_BACKUP="$APP_DIR/.env.backup.$(date +%Y%m%d-%H%M%S)"
  cp -p "$APP_DIR/.env" "$ENV_BACKUP"
  chmod 600 "$ENV_BACKUP"
  log "Existing .env backed up to $(basename "$ENV_BACKUP")"
  COMPLETED+=("Existing .env backed up")
fi
EXISTING_SECRET="$(env_get SESSION_SECRET || true)"
if [ "${#EXISTING_SECRET}" -ge 32 ]; then SESSION_SECRET_VALUE="$EXISTING_SECRET"; else SESSION_SECRET_VALUE="$(node -e 'process.stdout.write(require("crypto").randomBytes(48).toString("hex"))')"; fi
EXISTING_HOST="$(env_get HOST || true)"
HOST_VALUE="${EXISTING_HOST:-${HOST:-0.0.0.0}}"
EXISTING_TIMEOUT="$(env_get SESSION_TIMEOUT_MINUTES || true)"
EXISTING_PROXY="$(env_get TRUST_PROXY || true)"
EXISTING_COOKIE="$(env_get COOKIE_SECURE || true)"
APP_VERSION="$(node -p "require('./package.json').version")"

upsert_env NODE_ENV production
upsert_env HOST "$HOST_VALUE"
upsert_env PORT "$TARGET_PORT"
upsert_env APP_VERSION "$APP_VERSION"
upsert_env MC_STORAGE_ROOT "$STORAGE_ROOT"
upsert_env MC_DB_PATH "$DB_PATH"
upsert_env SESSION_SECRET "$SESSION_SECRET_VALUE"
upsert_env SESSION_TIMEOUT_MINUTES "${EXISTING_TIMEOUT:-720}"
upsert_env TRUST_PROXY "${EXISTING_PROXY:-0}"
upsert_env COOKIE_SECURE "${EXISTING_COOKIE:-auto}"
upsert_env MC_PM2_APP_NAME "$APP_NAME"
chmod 600 "$APP_DIR/.env"
if [ -n "$RUN_USER" ]; then chown "$RUN_USER:" "$APP_DIR/.env"; fi
log "Environment configured (secrets are not printed)."
COMPLETED+=("Protected .env configured")

# ---------- 7. Static proot runtime ----------
PROOT_DEST="$STORAGE_ROOT/bin/proot"
if [ -x "$PROOT_DEST" ] && "$PROOT_DEST" --version >/dev/null 2>&1; then
  log "Static proot already present at $PROOT_DEST"
  COMPLETED+=("proot runtime already installed")
else
  PROOT_TMP="$STORAGE_ROOT/tmp/proot.download.$$"
  log "Downloading static proot v5.5.0..."
  if curl -fsSL --retry 2 --max-time 120 -o "$PROOT_TMP" "$PROOT_URL"; then
    PROOT_SUM="$(node -e 'const c=require("crypto"),f=require("fs");const h=c.createHash("sha256");h.update(f.readFileSync(process.argv[1]));process.stdout.write(h.digest("hex"))' "$PROOT_TMP")"
    if [ "$PROOT_SUM" = "$PROOT_SHA256" ]; then
      chmod 755 "$PROOT_TMP"
      mv -f "$PROOT_TMP" "$PROOT_DEST"
      if [ -n "$RUN_USER" ]; then chown "$RUN_USER:" "$PROOT_DEST"; fi
      log "proot installed and checksum verified."
      COMPLETED+=("proot runtime installed")
    else
      rm -f "$PROOT_TMP"
      warn "proot download failed checksum verification. Provisioning will report the runtime as unavailable until proot is installed."
    fi
  else
    rm -f "$PROOT_TMP"
    warn "Could not download proot. Provisioning will report the runtime as unavailable until storage/bin/proot is provided."
  fi
fi

# ---------- 8. Dependencies and frontend build ----------
log "Installing backend dependencies..."
npm ci --prefix backend --no-audit --no-fund
log "Installing frontend dependencies..."
npm ci --prefix frontend --no-audit --no-fund
log "Building frontend..."
npm run build --prefix frontend
COMPLETED+=("Dependencies installed and frontend built")

if [ -n "$RUN_USER" ]; then
  chown -R "$RUN_USER:" "$STORAGE_ROOT"
  mkdir -p "$PM2_HOME_DIR"
  chown -R "$RUN_USER:" "$PM2_HOME_DIR"
  chmod 700 "$PM2_HOME_DIR"
fi

# ---------- 9. Database and bootstrap administrator ----------
log "Initializing database and checking bootstrap administrator..."
if ! run_as node scripts/bootstrap-admin.js; then
  if [ -z "${BOOTSTRAP_ADMIN_PASSWORD:-}" ] && [ -t 0 ]; then
    echo
    read -r -p "Bootstrap super-admin username [adminuser-admin]: " BOOTSTRAP_ADMIN_USERNAME
    BOOTSTRAP_ADMIN_USERNAME="${BOOTSTRAP_ADMIN_USERNAME:-adminuser-admin}"
    read -r -p "Bootstrap super-admin email [admin@miracle.local]: " BOOTSTRAP_ADMIN_EMAIL
    BOOTSTRAP_ADMIN_EMAIL="${BOOTSTRAP_ADMIN_EMAIL:-admin@miracle.local}"
    read -r -s -p "Bootstrap super-admin password (10+ characters, hidden): " BOOTSTRAP_ADMIN_PASSWORD; echo
    read -r -s -p "Repeat password: " BOOTSTRAP_ADMIN_PASSWORD_CONFIRM; echo
    [ "$BOOTSTRAP_ADMIN_PASSWORD" = "$BOOTSTRAP_ADMIN_PASSWORD_CONFIRM" ] || die "Passwords do not match. Nothing was changed." 2
    export BOOTSTRAP_ADMIN_USERNAME BOOTSTRAP_ADMIN_EMAIL BOOTSTRAP_ADMIN_PASSWORD
    run_as node scripts/bootstrap-admin.js || die "Bootstrap administrator could not be created." 2
  else
    die "No super administrator exists yet. Rerun with BOOTSTRAP_ADMIN_USERNAME=adminuser-admin BOOTSTRAP_ADMIN_PASSWORD='...' bash install.sh" 2
  fi
fi
COMPLETED+=("Database initialized; super administrator present")

# ---------- 10. Templates ----------
if [ "$SKIP_TEMPLATES" = "1" ]; then
  SKIPPED+=("Template preparation skipped (SKIP_TEMPLATE_PREPARE=1)")
else
  TEMPLATE_LIST="${MC_PREPARE_TEMPLATES:-ubuntu-24.04,ubuntu-22.04}"
  IFS=',' read -r -a TEMPLATE_IDS <<< "$TEMPLATE_LIST"
  log "Preparing templates: ${TEMPLATE_IDS[*]} (cached for fast provisioning)..."
  if run_as node scripts/prepare-templates.js "${TEMPLATE_IDS[@]}"; then
    COMPLETED+=("Templates prepared: ${TEMPLATE_IDS[*]}")
  else
    warn "Template preparation did not finish. You can retry from Admin → Runtime or with: node scripts/prepare-templates.js"
  fi
fi

# ---------- 11. Start through PM2 ----------
log "Starting panel through PM2..."
if run_as "$PM2_BIN" describe "$APP_NAME" >/dev/null 2>&1; then
  run_as "$PM2_BIN" startOrReload ecosystem.config.cjs --update-env >/dev/null
else
  run_as "$PM2_BIN" start ecosystem.config.cjs --update-env >/dev/null
fi
if run_as "$PM2_BIN" save >/dev/null 2>&1; then COMPLETED+=("PM2 process saved"); else warn "pm2 save failed; run 'pm2 save' manually after installation."; fi
COMPLETED+=("Panel started with PM2 as '$APP_NAME'")

# ---------- 12. Verify health ----------
log "Waiting for the HTTP health endpoint on port $TARGET_PORT..."
HEALTH_OK=0
for _ in $(seq 1 40); do
  if node -e '
    const port = process.argv[1];
    fetch("http://127.0.0.1:" + port + "/api/health").then(async (r) => {
      const body = await r.text();
      process.exit(r.ok && body.includes("\"status\":\"ok\"") ? 0 : 1);
    }).catch(() => process.exit(1));
  ' "$TARGET_PORT"; then HEALTH_OK=1; break; fi
  sleep 1
done
if [ "$HEALTH_OK" -ne 1 ]; then
  warn "Health endpoint did not answer. Recent PM2 log lines follow:"
  run_as "$PM2_BIN" logs "$APP_NAME" --lines 25 --nostream 2>/dev/null || true
  die "Panel did not become healthy on port $TARGET_PORT. Run 'bash scripts/doctor.sh' and check storage/logs/panel.log." 1
fi
COMPLETED+=("HTTP health check passed")

# ---------- 13. Summary ----------
DISPLAY_HOST="$HOST_VALUE"
if [ "$DISPLAY_HOST" = "0.0.0.0" ] || [ "$DISPLAY_HOST" = "::" ]; then DISPLAY_HOST="localhost"; fi
echo
echo "=============================================================="
echo " Miracle Cloud installation summary"
echo "=============================================================="
echo "Completed:"
for item in "${COMPLETED[@]}"; do echo "  [ok] $item"; done
if [ "${#WARNINGS[@]}" -gt 0 ]; then
  echo "Warnings:"
  for item in "${WARNINGS[@]}"; do echo "  [warn] $item"; done
fi
if [ "${#SKIPPED[@]}" -gt 0 ]; then
  echo "Skipped / unsupported:"
  for item in "${SKIPPED[@]}"; do echo "  [skip] $item"; done
fi
echo
echo "Panel URL:      http://${DISPLAY_HOST}:${TARGET_PORT}"
echo "Health check:   http://${DISPLAY_HOST}:${TARGET_PORT}/api/health"
echo "PM2 process:    ${APP_NAME} (logs: ${PM2_BIN} logs ${APP_NAME})"
echo "Storage:        ${STORAGE_ROOT}"
echo "Bootstrap user: ${BOOTSTRAP_ADMIN_USERNAME:-adminuser-admin} (existing administrators are never reset)"
echo
echo "Runtime capabilities detected:"
run_as node -e '
  const c = require("./backend/src/services/capabilities").getCapabilities();
  console.log("  lightweight: " + (c.runtimes.lightweight.supported ? "proot " + (c.runtimes.lightweight.version || "") + " ready (shared host kernel)" : "unavailable - " + c.runtimes.lightweight.reason));
  console.log("  templates:   " + c.templates.ready + " of " + c.templates.total + " ready");
  console.log("  qemu tcg:    " + (c.runtimes.qemu.supported ? "installed; " + c.runtimes.qemu.reason : "not installed (optional)"));
  console.log("  terminal:    " + (c.terminal.available ? "browser terminal available" : "unavailable"));
  console.log("  sshx:        " + (c.sshx.ready ? "available" : "unavailable - " + c.sshx.reason));
' 2>/dev/null || echo "  (run 'bash scripts/doctor.sh' for detailed diagnostics)"
echo
echo "Next steps:"
echo "  1. Open http://${DISPLAY_HOST}:${TARGET_PORT} and sign in."
echo "  2. WARNING: rotate the bootstrap password immediately. The panel forces a password change at first sign-in."
echo "  3. Run 'bash scripts/doctor.sh' for diagnostics and 'bash scripts/backup.sh' before upgrades."
echo "  4. PM2 does not guarantee restart after every host reboot. Configure your host's supported startup hook"
echo "     (for example a cron @reboot entry or init script) to run: pm2 resurrect"
echo "  5. Docker, systemd, systemctl and KVM are not required or used."
echo "=============================================================="
