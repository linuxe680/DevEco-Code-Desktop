#!/bin/zsh
set -euo pipefail

# Regenerates alternate icon masters. The app bundle keeps every variant so
# switching the app icon never requires a reinstall or a server restart.
ROOT="${0:A:h:h}"
GRAPHITE="$ROOT/Resources/AppIconGraphite.png"

swift "$ROOT/Scripts/make-icon-graphite.swift" "$GRAPHITE"

ICONSET=$(mktemp -d)/AppIconGraphite.iconset
mkdir -p "$ICONSET"
sips -z 16 16     "$GRAPHITE" --out "$ICONSET/icon_16x16.png"      >/dev/null
sips -z 32 32     "$GRAPHITE" --out "$ICONSET/icon_16x16@2x.png"   >/dev/null
sips -z 32 32     "$GRAPHITE" --out "$ICONSET/icon_32x32.png"      >/dev/null
sips -z 64 64     "$GRAPHITE" --out "$ICONSET/icon_32x32@2x.png"   >/dev/null
sips -z 128 128   "$GRAPHITE" --out "$ICONSET/icon_128x128.png"    >/dev/null
sips -z 256 256   "$GRAPHITE" --out "$ICONSET/icon_128x128@2x.png" >/dev/null
sips -z 256 256   "$GRAPHITE" --out "$ICONSET/icon_256x256.png"    >/dev/null
sips -z 512 512   "$GRAPHITE" --out "$ICONSET/icon_256x256@2x.png" >/dev/null
sips -z 512 512   "$GRAPHITE" --out "$ICONSET/icon_512x512.png"    >/dev/null
sips -z 1024 1024 "$GRAPHITE" --out "$ICONSET/icon_512x512@2x.png" >/dev/null

iconutil -c icns "$ICONSET" -o "$ROOT/Resources/AppIconGraphite.icns"
echo "Wrote $ROOT/Resources/AppIconGraphite.icns"
