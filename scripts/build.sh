#!/usr/bin/env bash
# Build Immich from $INSTALL_DIR/src into $INSTALL_DIR/app. Runs as a normal user (no sudo).
# Downloads the exact tool versions the checked-out release expects (Node, pnpm, jellyfin-ffmpeg,
# uv/Python, mise) into $INSTALL_DIR/opt, so it also works for upgrades.
set -euo pipefail

INSTALL_DIR="${INSTALL_DIR:?INSTALL_DIR must be set}"
SRC="$INSTALL_DIR/src"
OPT="$INSTALL_DIR/opt"
APP_NEW="$INSTALL_DIR/app.new"
mkdir -p "$OPT"

case "$(uname -m)" in
  x86_64)  NODE_ARCH=linux-x64;   FF_ARCH=linux64;    MISE_ARCH=linux-x64 ;;
  aarch64) NODE_ARCH=linux-arm64; FF_ARCH=linuxarm64; MISE_ARCH=linux-arm64 ;;
  *) echo "Unsupported architecture: $(uname -m)"; exit 1 ;;
esac

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

# ---------- Tool versions required by this release ----------
NODE_VERSION=$(tr -d 'v \n' < "$SRC/.nvmrc")
FFMPEG_VERSION=$(grep -A1 'jellyfin/jellyfin-ffmpeg"\]' "$SRC/mise.toml" | grep -oE '[0-9][0-9.]*-[0-9]+' | head -1)
MISE_VERSION=$(grep -oE 'jdx/mise:[0-9.]+' "$SRC/server/Dockerfile" | head -1 | cut -d: -f2)
PYTHON_VERSION=$(grep -m1 -oE 'python:[0-9]+\.[0-9]+' "$SRC/machine-learning/Dockerfile" | cut -d: -f2)

log "Tools: node $NODE_VERSION, jellyfin-ffmpeg $FFMPEG_VERSION, mise $MISE_VERSION, python $PYTHON_VERSION"

if [ ! -x "$OPT/node-v$NODE_VERSION-$NODE_ARCH/bin/node" ]; then
  log "Downloading Node.js $NODE_VERSION"
  curl -fsSL "https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-$NODE_ARCH.tar.xz" | tar -xJ -C "$OPT"
fi
ln -sfn "node-v$NODE_VERSION-$NODE_ARCH" "$OPT/node"

if [ ! -x "$OPT/jellyfin-ffmpeg-$FFMPEG_VERSION/ffmpeg" ]; then
  log "Downloading jellyfin-ffmpeg $FFMPEG_VERSION"
  mkdir -p "$OPT/jellyfin-ffmpeg-$FFMPEG_VERSION"
  curl -fsSL "https://github.com/jellyfin/jellyfin-ffmpeg/releases/download/v$FFMPEG_VERSION/jellyfin-ffmpeg_${FFMPEG_VERSION}_portable_${FF_ARCH}-gpl.tar.xz" \
    | tar -xJ -C "$OPT/jellyfin-ffmpeg-$FFMPEG_VERSION"
fi
ln -sfn "jellyfin-ffmpeg-$FFMPEG_VERSION" "$OPT/jellyfin-ffmpeg"

if [ ! -x "$OPT/uv/uv" ]; then
  log "Downloading uv"
  curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR="$OPT/uv" UV_NO_MODIFY_PATH=1 sh >/dev/null
fi

if [ ! -x "$OPT/mise-$MISE_VERSION" ]; then
  log "Downloading mise $MISE_VERSION"
  curl -fsSL -o "$OPT/mise-$MISE_VERSION" "https://github.com/jdx/mise/releases/download/v$MISE_VERSION/mise-v$MISE_VERSION-$MISE_ARCH"
  chmod +x "$OPT/mise-$MISE_VERSION"
fi

export PATH="$OPT/node/bin:$OPT/pnpm:$PATH"
export COREPACK_ENABLE_DOWNLOAD_PROMPT=0 COREPACK_HOME="$OPT/corepack" CI=1
mkdir -p "$OPT/pnpm"
corepack enable pnpm --install-directory "$OPT/pnpm"

cd "$SRC"
rm -rf "$APP_NEW"
mkdir -p "$APP_NEW/build"

# ---------- Server ----------
log "Building SDKs"
pnpm --filter @immich/sdk install --frozen-lockfile
pnpm --filter @immich/sdk build
pnpm --filter @immich/plugin-sdk install --frozen-lockfile
pnpm --filter @immich/plugin-sdk build

log "Building server"
pnpm --filter immich install --frozen-lockfile
pnpm --filter immich build
# Keep optional deps so sharp uses its prebuilt libvips (Ubuntu's libvips is usually too old for sharp)
pnpm --filter immich --prod deploy "$APP_NEW/server"
node -e "require('$APP_NEW/server/node_modules/sharp'); console.log('sharp OK')"

# ---------- Web ----------
log "Building web UI"
pnpm --filter immich-web install --frozen-lockfile
pnpm --filter immich-web build
cp -r web/build "$APP_NEW/build/www"

# ---------- CLI ----------
log "Building CLI"
pnpm --filter @immich/cli install --frozen-lockfile
pnpm --filter @immich/cli build
pnpm --filter @immich/cli --prod --no-optional deploy "$APP_NEW/cli"
ln -sfn ../../cli/bin/immich "$APP_NEW/server/bin/immich"

# ---------- Core plugin (wasm) ----------
log "Building core plugin"
export MISE_TRUSTED_CONFIG_PATHS="$SRC/mise.toml" MISE_DATA_DIR="$OPT/mise-data" \
       MISE_DISABLE_TOOLS=flutter,java,terragrunt,opentofu,restic
"$OPT/mise-$MISE_VERSION" install --locked
"$OPT/mise-$MISE_VERSION" //:plugins
mkdir -p "$APP_NEW/build/plugins/immich-plugin-core"
cp -r packages/plugin-core/dist packages/plugin-core/manifest.json "$APP_NEW/build/plugins/immich-plugin-core/"

# ---------- Reverse-geocoding data ----------
log "Downloading geodata"
G="$APP_NEW/build/geodata"
mkdir -p "$G"
curl -fsSL -o "$G/cities500.zip" https://download.geonames.org/export/dump/cities500.zip
unzip -oq "$G/cities500.zip" -d "$G" && rm "$G/cities500.zip"
for f in admin1CodesASCII.txt admin2Codes.txt countryInfo.txt; do
  curl -fsSL -o "$G/$f" "https://download.geonames.org/export/dump/$f"
done
curl -fsSL -o "$G/ne_10m_admin_0_countries.geojson" \
  https://raw.githubusercontent.com/nvkelso/natural-earth-vector/v5.1.2/geojson/ne_10m_admin_0_countries.geojson
date --iso-8601=seconds | tr -d '\n' > "$G/geodata-date.txt"

# ---------- Machine learning ----------
log "Installing machine-learning environment"
(cd "$SRC/machine-learning" && \
  UV_PYTHON_INSTALL_DIR="$OPT/python" UV_CACHE_DIR="$OPT/uv-cache" \
  "$OPT/uv/uv" sync --frozen --extra cpu --no-dev --python "$PYTHON_VERSION")

# ---------- Swap in the new build ----------
rm -rf "$INSTALL_DIR/app.old"
[ -d "$INSTALL_DIR/app" ] && mv "$INSTALL_DIR/app" "$INSTALL_DIR/app.old"
mv "$APP_NEW" "$INSTALL_DIR/app"
log "Build complete: $INSTALL_DIR/app"
