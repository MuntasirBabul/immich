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

# Phone / LAN access on WSL. In NAT mode WSL ports only exist on Windows localhost ([::1]), so we
# add a Windows port proxy LAN -> [::1] (survives WSL IP changes) plus a firewall rule limited to
# the local subnet and Tailscale. In mirrored mode only a Hyper-V firewall rule is needed.
PS=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
FW_RULE="Immich $IMMICH_PORT"
WSL_VM_ID='{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}'

win_ps() { "$PS" -NoProfile -Command "$1" 2>/dev/null | tr -d '\r'; }

# Run a PowerShell snippet as Windows Administrator (shows a UAC prompt)
win_admin() {
  local enc
  enc=$(printf '%s' "$1" | iconv -t UTF-16LE | base64 -w0)
  "$PS" -NoProfile -Command "Start-Process powershell -Verb RunAs -Wait -WindowStyle Hidden -ArgumentList '-NoProfile','-EncodedCommand','$enc'"
}

net_mode() { wslinfo --networking-mode 2>/dev/null || echo nat; }

phone_enabled() {
  win_ps "if (Get-NetFirewallRule -DisplayName '$FW_RULE' -ErrorAction SilentlyContinue) {'y'};
    if (Get-NetFirewallHyperVRule -Name 'Immich-$IMMICH_PORT' -ErrorAction SilentlyContinue) {'y'}" | grep -q y || return 1
  [ "$(net_mode)" = mirrored ] || win_ps "netsh interface portproxy show v4tov6" | grep -qE "0\.0\.0\.0 +$IMMICH_PORT "
}

phone_urls() {
  local lan ts
  lan=$(win_ps "(Get-NetIPConfiguration | ? { \$_.IPv4DefaultGateway -and \$_.InterfaceAlias -notlike 'vEthernet*' }).IPv4Address.IPAddress" | head -1)
  ts=$(win_ps "(Get-NetIPAddress -InterfaceAlias Tailscale -AddressFamily IPv4 -ErrorAction SilentlyContinue).IPAddress")
  [ -z "$lan" ] || echo "  same Wi-Fi:     http://$lan:$IMMICH_PORT"
  [ -z "$ts" ]  || echo "  via Tailscale:  http://$ts:$IMMICH_PORT"
}

phone_on() {
  need_wsl
  local fw="Remove-NetFirewallRule -DisplayName '$FW_RULE' -ErrorAction SilentlyContinue;
    New-NetFirewallRule -DisplayName '$FW_RULE' -Direction Inbound -Protocol TCP -LocalPort $IMMICH_PORT -Action Allow -Profile Any -RemoteAddress LocalSubnet,100.64.0.0/10 | Out-Null;"
  echo "Enabling phone access ($(net_mode) networking) - approve the Windows admin (UAC) prompt..."
  if [ "$(net_mode)" = mirrored ]; then
    win_admin "$fw Remove-NetFirewallHyperVRule -Name 'Immich-$IMMICH_PORT' -ErrorAction SilentlyContinue;
      New-NetFirewallHyperVRule -Name 'Immich-$IMMICH_PORT' -DisplayName '$FW_RULE' -Direction Inbound -VMCreatorId '$WSL_VM_ID' -Protocol TCP -LocalPorts $IMMICH_PORT | Out-Null"
  else
    win_admin "$fw netsh interface portproxy delete v4tov6 listenaddress=0.0.0.0 listenport=$IMMICH_PORT | Out-Null;
      netsh interface portproxy add v4tov6 listenaddress=0.0.0.0 listenport=$IMMICH_PORT connectaddress=::1 connectport=$IMMICH_PORT"
  fi
  if phone_enabled; then
    echo "Phone access on. In the Immich app, use one of these as the server URL:"; phone_urls
  else
    echo "Phone access was not enabled (UAC prompt declined?)."; return 1
  fi
}

phone_off() {
  need_wsl
  echo "Disabling phone access - approve the Windows admin (UAC) prompt..."
  win_admin "netsh interface portproxy delete v4tov6 listenaddress=0.0.0.0 listenport=$IMMICH_PORT | Out-Null;
    Remove-NetFirewallRule -DisplayName '$FW_RULE' -ErrorAction SilentlyContinue;
    Remove-NetFirewallHyperVRule -Name 'Immich-$IMMICH_PORT' -ErrorAction SilentlyContinue"
  if phone_enabled; then echo "Still enabled (UAC prompt declined?)."; return 1; fi
  echo "Phone access off."
}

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
      if phone_enabled; then printf '%-16s %s\n' "phone access" "on"; phone_urls
      else printf '%-16s %s\n' "phone access" "off (enable: immich phone-on)"; fi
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
  phone-on)
    phone_on ;;
  phone-off)
    phone_off ;;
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
  phone-on       Let phones on your Wi-Fi / Tailscale connect (Windows admin prompt)
  phone-off      Block access from other devices again
  shutdown       Shut down WSL entirely (frees all RAM)
EOF
    ;;
esac
