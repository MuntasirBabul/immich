#!/usr/bin/env bash
# Immich control script (native install). Usage: immich <command>
set -euo pipefail

CONF=/etc/immich/native.conf
[ -r "$CONF" ] || { echo "Missing $CONF - run install.sh first."; exit 1; }
. "$CONF"
IMMICH_PORT="${IMMICH_PORT:-2283}"
REDIS_SERVICE="${REDIS_SERVICE:-valkey-server}"
SERVICES="immich-server immich-ml"
URL="http://localhost:$IMMICH_PORT"

# WSL helpers (only used when running under WSL)
IS_WSL=false; grep -qi microsoft /proc/version 2>/dev/null && IS_WSL=true
DISTRO="${WSL_DISTRO_NAME:-}"
TASK="Immich WSL"
SCHTASKS=/mnt/c/Windows/System32/schtasks.exe
WSLEXE=/mnt/c/Windows/System32/wsl.exe

need_wsl() { $IS_WSL || { echo "This command only applies to WSL."; exit 1; }; }

wait_ready() {
  echo -n "Waiting for Immich"
  for _ in $(seq 1 60); do
    if curl -sf -m 2 "$URL/api/server/ping" >/dev/null; then echo " - ready at $URL"; return 0; fi
    echo -n "."; sleep 2
  done
  echo " - not responding yet. Check: immich logs"; return 1
}

backup() {
  local out="$INSTALL_DIR/backups/manual-backup-$(date +%Y%m%d-%H%M%S).sql.gz"
  mkdir -p "$INSTALL_DIR/backups"
  sudo -u postgres pg_dumpall --clean --if-exists | gzip > "$out"
  echo "Database backup saved to $out"
  if [ -n "${BACKUP_COPY_DIR:-}" ] && [ -d "$BACKUP_COPY_DIR" ]; then
    cp "$out" "$BACKUP_COPY_DIR/" && echo "Copy saved to $BACKUP_COPY_DIR/$(basename "$out")"
  fi
}

case "${1:-help}" in
  start)
    sudo systemctl start postgresql "$REDIS_SERVICE" $SERVICES
    wait_ready ;;
  stop)
    sudo systemctl stop $SERVICES
    echo "Immich stopped (database still running; 'immich shutdown' stops WSL entirely)." ;;
  restart)
    sudo systemctl restart $SERVICES
    wait_ready ;;
  status)
    for s in $SERVICES postgresql "$REDIS_SERVICE"; do printf '%-16s %s\n' "$s" "$(systemctl is-active "$s")"; done
    printf '%-16s %s\n' "web" "$(curl -sf -m 2 "$URL/api/server/ping" >/dev/null && echo "up ($URL)" || echo down)"
    v=$(curl -sf -m 2 "$URL/api/server/version" 2>/dev/null | sed -E 's/.*"major":([0-9]+),"minor":([0-9]+),"patch":([0-9]+).*/v\1.\2.\3/') \
      && printf '%-16s %s\n' "version" "$v" || true
    printf '%-16s %s\n' "media" "$MEDIA_DIR"
    if $IS_WSL; then
      printf '%-16s %s\n' "autostart" "$($SCHTASKS /query /tn "$TASK" >/dev/null 2>&1 && echo on || echo off)"
    fi
    free -h | awk 'NR==2{printf "%-16s %s used of %s\n", "memory", $3, $2}' ;;
  logs)
    sudo journalctl -u "${2:-immich-server}" -f -n 50 ;;
  autostart-on)
    need_wsl
    [ -n "$DISTRO" ] || { echo "WSL_DISTRO_NAME not set."; exit 1; }
    $SCHTASKS /create /f /tn "$TASK" /sc onlogon /rl limited \
      /tr "C:\\Windows\\System32\\conhost.exe --headless wsl.exe -d $DISTRO --exec sleep infinity"
    echo "Immich will start automatically when you log in to Windows." ;;
  autostart-off)
    need_wsl
    $SCHTASKS /delete /f /tn "$TASK"
    echo "Autostart removed." ;;
  shutdown)
    need_wsl
    echo "Shutting down WSL completely (frees all its RAM)..."
    $WSLEXE --shutdown ;;
  backup)
    backup ;;
  update)
    ver="${2:-}"
    [ -n "$ver" ] || { echo "Usage: immich update v3.5.0   (see https://github.com/immich-app/immich/releases)"; exit 1; }
    echo "Read the release notes for breaking changes first: https://github.com/immich-app/immich/releases/tag/$ver"
    echo "Backing up database..."; backup
    git -C "$INSTALL_DIR/src" fetch -q --depth 1 origin tag "$ver"
    git -C "$INSTALL_DIR/src" checkout -q "$ver"
    echo "Building $ver (takes several minutes, log: $INSTALL_DIR/build.log)..."
    if ! INSTALL_DIR="$INSTALL_DIR" bash "$REPO_DIR/scripts/build.sh" > "$INSTALL_DIR/build.log" 2>&1; then
      tail -20 "$INSTALL_DIR/build.log"
      echo "Build failed - the running version was not changed. See $INSTALL_DIR/build.log"; exit 1
    fi
    sudo systemctl restart $SERVICES
    wait_ready ;;
  rollback)
    [ -d "$INSTALL_DIR/app.old" ] || { echo "No previous build to roll back to."; exit 1; }
    sudo systemctl stop $SERVICES
    mv "$INSTALL_DIR/app" "$INSTALL_DIR/app.failed" && mv "$INSTALL_DIR/app.old" "$INSTALL_DIR/app"
    rm -rf "$INSTALL_DIR/app.failed"
    echo "Rolled back app build. If the DB was migrated, restore a backup from $INSTALL_DIR/backups."
    sudo systemctl start $SERVICES
    wait_ready ;;
  *)
    cat <<EOF
Immich control - usage: immich <command>

  start          Start Immich
  stop           Stop Immich (frees ML/server RAM)
  restart        Restart Immich
  status         Show service status, version, memory
  logs [unit]    Follow live logs (default immich-server; or immich-ml)
  backup         Back up the database
  update <ver>   Upgrade to a release, e.g. immich update v3.5.0 (backs up first)
  rollback       Switch back to the previous build after a bad update

  WSL only:
  autostart-on   Start Immich automatically at Windows login
  autostart-off  Remove automatic start
  shutdown       Shut down WSL entirely (frees all RAM)
EOF
    ;;
esac
