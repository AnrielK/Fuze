#!/bin/bash
# Sestaví TorrentEngine jako statickou knihovnu pro iOS (arm64, zařízení).
set -euo pipefail
cd "$(dirname "$0")"
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
CLANG=$(xcrun --sdk iphoneos -f clang)
CLANGXX=$(xcrun --sdk iphoneos -f clang++)
FLAGS="-isysroot $SDK -arch arm64 -miphoneos-version-min=17.0"
go mod tidy
mkdir -p build
GOOS=ios GOARCH=arm64 CGO_ENABLED=1 \
  CC="$CLANG $FLAGS" CXX="$CLANGXX $FLAGS" \
  CGO_CFLAGS="$FLAGS" CGO_CXXFLAGS="$FLAGS" CGO_LDFLAGS="$FLAGS" \
  go build -trimpath -buildmode=c-archive -ldflags="-s -w" -o build/libtorrentengine.a .
ls -la build
