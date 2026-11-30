#!/usr/bin/env bash
# Native (no Docker) Immich installer for Ubuntu / Ubuntu on WSL2.
#
# Usage:
#   cp config.example.env config.env   # then edit it
#   ./install.sh
#
# Run as your normal user (not root); the script calls sudo where needed.
# Safe to re-run: existing database and media are never overwritten.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
log()  { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARNING: %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# ---------- Configuration ----------
[ -f "$REPO_DIR/config.env" ] && . "$REPO_DIR/config.env"

IMMICH_VERSION="${IMMICH_VERSION:-latest}"
INSTALL_DIR="${INSTALL_DIR:-$HOME/immich}"
MEDIA_DIR="${MEDIA_DIR:-}"
RESTORE_DUMP="${RESTORE_DUMP:-}"
BACKUP_COPY_DIR="${BACKUP_COPY_DIR:-}"
VCHORD_VERSION="${VCHORD_VERSION:-0.5.3}"
IMMICH_PORT="${IMMICH_PORT:-2283}"
PHONE_ACCESS="${PHONE_ACCESS:-false}"
TZ_NAME="${TZ_NAME:-$(cat /etc/timezone 2>/dev/null || timedatectl show -p Timezone --value 2>/dev/null || echo Etc/UTC)}"

[ "$(id -u)" -ne 0 ] || die "Run as your normal user, not root (sudo is used where needed)."
[ -n "$MEDIA_DIR" ] || die "Set MEDIA_DIR in config.env (where photos are stored, e.g. /mnt/i/Photos)."
[ -z "$RESTORE_DUMP" ] || [ -f "$RESTORE_DUMP" ] || die "RESTORE_DUMP file not found: $RESTORE_DUMP"
[ "$(ps -p 1 -o comm=)" = "systemd" ] || die "systemd is not running. On WSL add '[boot]\nsystemd=true' to /etc/wsl.conf, then run 'wsl --shutdown' and reopen."
. /etc/os-release; [ "${ID:-}" = "ubuntu" ] || warn "Tested on Ubuntu only (found ${PRETTY_NAME:-unknown})."
case "$(uname -m)" in x86_64) DEB_ARCH=amd64 ;; aarch64) DEB_ARCH=arm64 ;; *) die "Unsupported architecture" ;; esac

if [ "$IMMICH_VERSION" = "latest" ]; then
  IMMICH_VERSION=$(curl -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/immich-app/immich/releases/latest | sed 's|.*/tag/||')
fi
USER_NAME="$(id -un)"

log "Installing Immich $IMMICH_VERSION"
echo "  install dir : $INSTALL_DIR"
echo "  media dir   : $MEDIA_DIR"
echo "  restore dump: ${RESTORE_DUMP:-<none, fresh install>}"
echo "  timezone    : $TZ_NAME"
sudo -v

if curl -s -o /dev/null -m 3 "http://localhost:$IMMICH_PORT" && ! systemctl is-active -q immich-server; then
  die "Port $IMMICH_PORT is already in use (Docker Desktop Immich still running?). Stop it first."
fi

# ---------- 1. System packages ----------
log "Installing system packages"
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  postgresql postgresql-contrib build-essential python3 pkg-config git curl ca-certificates \
  perl unzip xz-utils locales
if apt-cache show valkey-server >/dev/null 2>&1; then REDIS_PKG=valkey-server; else REDIS_PKG=redis-server; fi
sudo apt-get install -y --no-install-recommends "$REDIS_PKG"
sudo apt-get install -y --no-install-recommends libmimalloc3 2>/dev/null || true

PG_VERSION=$(ls /usr/lib/postgresql | sort -n | tail -1)
log "PostgreSQL $PG_VERSION + pgvector + VectorChord $VCHORD_VERSION"
sudo apt-get install -y --no-install-recommends "postgresql-$PG_VERSION-pgvector"
if ! dpkg -s "postgresql-$PG_VERSION-vchord" >/dev/null 2>&1; then
  tmp=$(mktemp -d)
  curl -fL -o "$tmp/vchord.deb" \
    "https://github.com/supervc-stack/VectorChord/releases/download/$VCHORD_VERSION/postgresql-$PG_VERSION-vchord_${VCHORD_VERSION}-1_${DEB_ARCH}.deb"
  sudo apt-get install -y "$tmp/vchord.deb"
  rm -rf "$tmp"
fi

# ---------- 2. Locale (Immich's Docker DB uses en_US.UTF-8) ----------
log "Generating en_US.UTF-8 locale"
sudo sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
grep -q '^en_US.UTF-8 UTF-8' /etc/locale.gen || echo 'en_US.UTF-8 UTF-8' | sudo tee -a /etc/locale.gen >/dev/null
sudo locale-gen

# ---------- 3. PostgreSQL cluster ----------
psql_su() { sudo -u postgres psql -X "$@"; }
db_exists() { psql_su -lqt | cut -d'|' -f1 | grep -qw "$1"; }

CLUSTER_LOCALE=$(psql_su -tAc "select datcollate from pg_database where datname='template1'" 2>/dev/null || echo "")
if ! db_exists immich && [[ ! "$CLUSTER_LOCALE" =~ ^en_US\.(UTF-8|utf8)$ ]]; then
  OTHER_DBS=$(psql_su -tAc "select count(*) from pg_database where datname not in ('postgres','template0','template1')")
  [ "$OTHER_DBS" = "0" ] || die "PostgreSQL cluster has other databases and locale $CLUSTER_LOCALE; won't recreate it automatically."
  log "Recreating empty PostgreSQL cluster with en_US.UTF-8 locale"
  sudo pg_dropcluster "$PG_VERSION" main --stop || true
  sudo pg_createcluster "$PG_VERSION" main --locale=en_US.UTF-8
fi
echo "shared_preload_libraries = 'vchord'" | sudo tee "/etc/postgresql/$PG_VERSION/main/conf.d/immich.conf" >/dev/null
sudo systemctl enable -q postgresql "$REDIS_PKG"
sudo systemctl restart postgresql "$REDIS_PKG"

# ---------- 4. Source + build ----------
log "Fetching Immich source ($IMMICH_VERSION)"
mkdir -p "$INSTALL_DIR"
if [ -d "$INSTALL_DIR/src/.git" ]; then
  git -C "$INSTALL_DIR/src" fetch -q --depth 1 origin tag "$IMMICH_VERSION"
  git -C "$INSTALL_DIR/src" checkout -q "$IMMICH_VERSION"
else
  git clone -q --depth 1 --branch "$IMMICH_VERSION" https://github.com/immich-app/immich.git "$INSTALL_DIR/src"
fi
INSTALL_DIR="$INSTALL_DIR" bash "$REPO_DIR/scripts/build.sh"

# ---------- 5. Database ----------
if [ -f /etc/immich/server.env ]; then
  DB_PASSWORD=$(sudo grep -E '^DB_PASSWORD=' /etc/immich/server.env | cut -d= -f2-)
fi
DB_PASSWORD="${DB_PASSWORD:-$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 32)}"

if db_exists immich; then
  log "Database 'immich' already exists - keeping it"
elif [ -n "$RESTORE_DUMP" ]; then
  log "Restoring database from $RESTORE_DUMP"
  RESTORE_LOG="$INSTALL_DIR/restore.log"
  { case "$RESTORE_DUMP" in *.gz) zcat "$RESTORE_DUMP" ;; *) cat "$RESTORE_DUMP" ;; esac; } \
    | sed "s/SELECT pg_catalog.set_config('search_path', '', false);/SELECT pg_catalog.set_config('search_path', 'public, pg_catalog', true);/g" \
    | psql_su --dbname=postgres -q > "$RESTORE_LOG" 2>&1 || true
  if grep -E 'ERROR|FATAL' "$RESTORE_LOG" | grep -vE 'already exists|current user cannot be dropped'; then
    warn "Unexpected errors during restore - see $RESTORE_LOG"
  fi
  db_exists immich || die "Restore failed: database 'immich' was not created. See $RESTORE_LOG"
else
  log "Creating empty database"
  psql_su -qc "CREATE DATABASE immich;"
fi
psql_su -qc "ALTER USER postgres WITH PASSWORD '${DB_PASSWORD}';"

# ---------- 6. Media location ----------
log "Configuring media location"
[ -d "$MEDIA_DIR" ] || mkdir -p "$MEDIA_DIR" 2>/dev/null || sudo mkdir -p "$MEDIA_DIR"
if [ -L /data ]; then
  [ "$(readlink /data)" = "$MEDIA_DIR" ] || sudo ln -sfn "$MEDIA_DIR" /data
elif [ -e /data ]; then
  die "/data already exists and is not a symlink. Move it away or point MEDIA_DIR at it."
else
  sudo ln -s "$MEDIA_DIR" /data
fi
# Media created by Docker is often root-owned (and drvfs on WSL can't chown), so fall back to root.
probe="$MEDIA_DIR/.immich-write-test-$$"
if touch "$probe" 2>/dev/null && rm -f "$probe" && \
   { [ ! -d "$MEDIA_DIR/library" ] || { touch "$MEDIA_DIR/library/.wt-$$" 2>/dev/null && rm -f "$MEDIA_DIR/library/.wt-$$"; }; }; then
  SERVER_USER="$USER_NAME"
else
  SERVER_USER=root
  warn "Media folder not writable by $USER_NAME - Immich server will run as root."
fi
echo "  server runs as: $SERVER_USER"

# ---------- 7. Config files ----------
log "Writing /etc/immich"
sudo install -d -m 755 /etc/immich
mkdir -p "$INSTALL_DIR/ml-cache"
MIMALLOC=$(ls /usr/lib/*-linux-gnu/libmimalloc.so.3 2>/dev/null | head -1 || true)

sudo tee /etc/immich/server.env >/dev/null <<EOF
NODE_ENV=production
TZ=$TZ_NAME
PATH=$INSTALL_DIR/opt/node/bin:$INSTALL_DIR/opt/jellyfin-ffmpeg:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
IMMICH_BUILD_DATA=$INSTALL_DIR/app/build
IMMICH_MEDIA_LOCATION=/data
IMMICH_PORT=$IMMICH_PORT
DB_HOSTNAME=127.0.0.1
DB_USERNAME=postgres
DB_PASSWORD=$DB_PASSWORD
DB_DATABASE_NAME=immich
REDIS_HOSTNAME=127.0.0.1
IMMICH_MACHINE_LEARNING_URL=http://127.0.0.1:3003
${MIMALLOC:+LD_PRELOAD=$MIMALLOC}
EOF
sudo chmod 600 /etc/immich/server.env

sudo tee /etc/immich/ml.env >/dev/null <<EOF
TZ=$TZ_NAME
PATH=$INSTALL_DIR/src/machine-learning/.venv/bin:/usr/bin:/bin
PYTHONPATH=$INSTALL_DIR/src/machine-learning
IMMICH_HOST=127.0.0.1
IMMICH_PORT=3003
MACHINE_LEARNING_CACHE_FOLDER=$INSTALL_DIR/ml-cache
HF_HOME=$INSTALL_DIR/ml-cache/hf-cache
MACHINE_LEARNING_MODEL_REVISION=v2
MACHINE_LEARNING_MODEL_TTL=300
EOF

sudo tee /etc/immich/native.conf >/dev/null <<EOF
# Used by the 'immich' control script
INSTALL_DIR=$INSTALL_DIR
REPO_DIR=$REPO_DIR
MEDIA_DIR=$MEDIA_DIR
IMMICH_PORT=$IMMICH_PORT
REDIS_SERVICE=$REDIS_PKG
BACKUP_COPY_DIR=$BACKUP_COPY_DIR
EOF

# ---------- 8. systemd services ----------
log "Installing systemd services"
sudo tee /etc/systemd/system/immich-ml.service >/dev/null <<EOF
[Unit]
Description=Immich machine learning
After=network.target

[Service]
User=$USER_NAME
WorkingDirectory=$INSTALL_DIR/src/machine-learning
EnvironmentFile=/etc/immich/ml.env
ExecStart=$INSTALL_DIR/src/machine-learning/.venv/bin/python -m immich_ml
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

sudo tee /etc/systemd/system/immich-server.service >/dev/null <<EOF
[Unit]
Description=Immich server
After=network.target postgresql.service $REDIS_PKG.service immich-ml.service
Requires=postgresql.service $REDIS_PKG.service
RequiresMountsFor=$MEDIA_DIR

[Service]
User=$SERVER_USER
WorkingDirectory=$INSTALL_DIR/app/server
EnvironmentFile=/etc/immich/server.env
ExecStart=$INSTALL_DIR/app/server/bin/start.sh
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable -q immich-ml immich-server
sudo systemctl restart immich-ml immich-server

# ---------- 9. Control script ----------
mkdir -p "$HOME/.local/bin"
chmod +x "$REPO_DIR/immich.sh"
ln -sfn "$REPO_DIR/immich.sh" "$HOME/.local/bin/immich"

log "Waiting for Immich to start (first start imports geodata, ~1-2 min)"
for _ in $(seq 1 90); do
  if curl -sf -m 2 "http://localhost:$IMMICH_PORT/api/server/ping" >/dev/null; then
    log "Immich $IMMICH_VERSION is running at http://localhost:$IMMICH_PORT"
    if grep -qi microsoft /proc/version 2>/dev/null; then
      if [ "$PHONE_ACCESS" = true ]; then
        log "Enabling phone access (Windows port proxy + firewall rule)"
        "$REPO_DIR/immich.sh" phone-on || warn "Phone access not enabled. Retry later with: immich phone-on"
      else
        echo "To use the Immich phone app on your Wi-Fi, run:  immich phone-on"
      fi
    fi
    echo "Manage it with:  immich help   (open a new terminal if 'immich' is not found)"
    exit 0
  fi
  sleep 2
done
warn "Immich did not respond yet. Check logs with: sudo journalctl -u immich-server -n 100"
