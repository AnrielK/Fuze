#!/bin/bash
# Stáhne VLCKit 4 (přehrávač VLC v aplikaci, s obrazem v obraze) do Modules/VLCKit/VLCKit.xcframework.
# Stejný balík jako CocoaPods `VLCKit` 4.0.0a26 (LGPL 2.1). Spouští CI i místní build.
set -euo pipefail

VERSION_URL="https://download.videolan.org/cocoapods/unstable/VLCKit-4.0-20261109-1916.zip"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/Modules/VLCKit/VLCKit.xcframework"

if [ -d "$DEST" ]; then
  echo "VLCKit už je v $DEST"
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
curl -fL --retry 3 -o "$WORK/vlckit.zip" "$VERSION_URL"
unzip -q "$WORK/vlckit.zip" -d "$WORK/unpacked"
FOUND="$(find "$WORK/unpacked" -type d -name 'VLCKit.xcframework' -prune | head -1)"
if [ -z "$FOUND" ]; then
  echo "V balíku VLCKit chybí VLCKit.xcframework" >&2
  find "$WORK/unpacked" -maxdepth 3 >&2
  exit 1
fi
mkdir -p "$ROOT/Modules/VLCKit"
mv "$FOUND" "$DEST"
ls "$DEST"
