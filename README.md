# Immich without Docker (Ubuntu / WSL2)

Scripts to install and run [Immich](https://immich.app) natively on Ubuntu, including Ubuntu on WSL2,
without Docker. This is useful when Docker Desktop's RAM use is too high.

> Immich does not officially support non-Docker installs. These scripts mirror what the official
> Docker images do. Read the release notes before every upgrade.

## What it installs

| Component | How |
|---|---|
| PostgreSQL (Ubuntu's default version) + pgvector + VectorChord | apt + VectorChord `.deb` |
| Valkey (or Redis) | apt |
| Node.js, pnpm, jellyfin-ffmpeg, uv/Python, mise | downloaded into `INSTALL_DIR/opt`, at the versions the Immich release pins |
| Immich server, web UI, CLI, core plugin | built from source into `INSTALL_DIR/app` |
| Machine learning (CPU) | Python venv in `INSTALL_DIR/src/machine-learning/.venv` |
| Services | `immich-server`, `immich-ml` (systemd) |
| Control command | `immich` (in `~/.local/bin`) |

Media is reached through `/data`, a symlink to `MEDIA_DIR`, which is the same path the Docker
container used. That means a database migrated from Docker works without rewriting any paths.

## Requirements

- Ubuntu 24.04+ (tested on 26.04), x86_64 or arm64
- systemd enabled. On WSL, `/etc/wsl.conf` needs:
  ```ini
  [boot]
  systemd=true
  ```
  Then run `wsl --shutdown` from Windows and reopen Ubuntu.
- A user with sudo rights, about 10 GB free for the build and tools, and at least 4 GB RAM

## Install

```bash
git clone <this repo> ~/immich-native
cd ~/immich-native
cp config.example.env config.env
nano config.env          # set MEDIA_DIR (and RESTORE_DUMP if migrating)
./install.sh
```

Then open http://localhost:2283.

### Migrating from Docker / Docker Desktop

1. While the Docker install is still running, dump the database:
   ```bash
   docker exec -t immich_postgres pg_dumpall --clean --if-exists --username=postgres | gzip > immich-dump.sql.gz
   ```
2. Note the Immich version (Administration → bottom of the page). Set `IMMICH_VERSION` to the
   **same** version.
3. Set `MEDIA_DIR` to the folder your Docker `UPLOAD_LOCATION` pointed to (on WSL, `I:\Photos` is `/mnt/i/Photos`).
4. Set `RESTORE_DUMP` to the dump file.
5. **Stop Docker Desktop**, so the port is free and two servers don't write to the same library.
6. Run `./install.sh`.

Accounts, albums, faces and sessions are all restored. Machine-learning models download again on
first use.

## Daily use

```
immich start | stop | restart | status
immich logs [immich-ml]
immich backup                # pg_dumpall to INSTALL_DIR/backups (+ BACKUP_COPY_DIR)
immich update v3.5.0         # backup, rebuild, restart
immich rollback              # go back to the previous build

# WSL only
immich autostart-on | autostart-off   # start at Windows login (hidden scheduled task)
immich phone-on | phone-off           # allow / block phones on your Wi-Fi + Tailscale
immich shutdown                        # wsl --shutdown, frees all RAM
```

### Phone app (WSL)

`immich phone-on` (run automatically by `install.sh` when `PHONE_ACCESS=true`) shows a Windows
UAC prompt and then prints the server URLs to enter in the Immich mobile app:

- `http://<PC LAN IP>:2283` for a phone on the same Wi-Fi
- `http://<PC Tailscale IP>:2283` from anywhere, if Tailscale is on both devices

The LAN IP comes from your router and can change, so give the PC a DHCP reservation or use Tailscale.
`immich status` shows whether phone access is on and lists the current URLs.

On WSL, Windows stops the distro shortly after the last terminal closes, so the services stop
with it. Use `immich autostart-on` to keep Immich running in the background.

## Notes / known gotchas (handled by the scripts)

- **Locale**: Docker's Postgres uses `en_US.UTF-8`. If the cluster lacks that locale, restoring
  a `pg_dumpall` drops `template1` and fails. The installer generates the locale and recreates an
  *empty* cluster with it.
- **sharp / libvips**: Ubuntu's libvips is usually older than sharp requires, so sharp's
  prebuilt libvips is used. It reads JPEG, PNG, WebP, TIFF, GIF, AVIF and HEIF, but
  **not HEVC-encoded HEIC** (iPhone photos). For those you need libvips ≥ sharp's minimum, built
  with libheif + libde265, and then a sharp rebuild with `SHARP_FORCE_GLOBAL_LIBVIPS=true`.
- **Geodata**: reverse-geocoding files (GeoNames + Natural Earth) are downloaded at build time.
  The server won't start without them.
- **File ownership**: media written by Docker is root-owned, and WSL's drvfs (`/mnt/x`) can't
  `chown`. If the media folder isn't writable by your user, `immich-server` runs as root.
- **Network**: Immich listens on all interfaces, but on WSL (NAT mode) only Windows `localhost`
  (`[::1]`) can reach it, and Windows Firewall blocks inbound connections on "Public" networks.
  `immich phone-on` adds a `netsh portproxy` from `0.0.0.0:2283` to `[::1]:2283`, which keeps working
  after WSL's internal IP changes. It also adds an inbound firewall rule that only accepts the local
  subnet and Tailscale (`100.64.0.0/10`). In `networkingMode=mirrored` it adds a Hyper-V firewall
  rule instead of the port proxy.
- **Not included**: hardware-accelerated ML/transcoding, and restic (the optional built-in remote backup feature).

## Files

| Path | Purpose |
|---|---|
| `install.sh` | Full install / re-install (idempotent; never overwrites an existing `immich` DB) |
| `scripts/build.sh` | Build a checked-out release (also used by `immich update`) |
| `immich.sh` | Control command, symlinked to `~/.local/bin/immich` |
| `/etc/immich/server.env`, `ml.env` | Service environment (DB password lives here, mode 600) |
| `/etc/immich/native.conf` | Paths used by `immich.sh` |
