#!/usr/bin/env bash
# One-time download of the MediaMTX binary into backend/bin/.
set -euo pipefail

V="${MEDIAMTX_VERSION:-1.11.3}"
DEST="$(cd "$(dirname "$0")/.." && pwd)/backend/bin"
mkdir -p "$DEST"

if [[ -x "$DEST/mediamtx" ]]; then
  echo "mediamtx already present at $DEST/mediamtx"
  exit 0
fi

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64)  MEDIA_ARCH="amd64" ;;
  aarch64) MEDIA_ARCH="arm64" ;;
  *) echo "unsupported architecture: $ARCH"; exit 1 ;;
esac

URL="https://github.com/bluenviron/mediamtx/releases/download/v${V}/mediamtx_v${V}_linux_${MEDIA_ARCH}.tar.gz"
echo "downloading $URL"
curl -fL -o /tmp/mediamtx.tar.gz "$URL"
tar -xzf /tmp/mediamtx.tar.gz -C "$DEST" mediamtx
chmod +x "$DEST/mediamtx"
rm -f /tmp/mediamtx.tar.gz
echo "installed $DEST/mediamtx (v${V})"
