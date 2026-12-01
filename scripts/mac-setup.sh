#!/bin/bash
# Připraví projekt pro Xcode na Macu: nainstaluje XcodeGen, vygeneruje Fuze.xcodeproj a otevře ho.
set -euo pipefail
cd "$(dirname "$0")/.."

if ! xcodebuild -version 2>/dev/null | grep -qE 'Xcode (2[6-9]|[3-9][0-9])'; then
  echo "Potřebuješ Xcode 26 nebo novější (kvůli iOS 26 SDK)."
  echo "Pokud ho máš, nastav ho: sudo xcode-select -s /Applications/Xcode.app"
  exit 1
fi

if ! command -v xcodegen >/dev/null; then
  if ! command -v brew >/dev/null; then
    echo "Chybí Homebrew, nainstaluj ho podle https://brew.sh a spusť skript znovu."
    exit 1
  fi
  brew install xcodegen
fi

if [ ! -f Config/Local.xcconfig ]; then
  cp Config/Local.xcconfig.example Config/Local.xcconfig
  echo "Vytvořen Config/Local.xcconfig – doplň do něj DEVELOPMENT_TEAM a bundle ID."
fi

xcodegen generate
open Fuze.xcodeproj
