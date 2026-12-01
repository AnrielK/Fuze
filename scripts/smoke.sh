#!/bin/bash
# Spustí appku v simulátoru s uloženým addonem, restartuje ji a ověří, že nespadla.
set -euo pipefail
APP="$1"
ID=com.anrielk.fuze
SITE=$(mktemp -d)
mkdir -p "$SITE/catalog/movie"
echo '{"id":"smoke","name":"Smoke","version":"1.0.0","types":["movie"],"resources":["catalog"],"catalogs":[{"type":"movie","id":"top"}]}' > "$SITE/manifest.json"
echo '{"metas":[{"id":"tt1","type":"movie","name":"Test"}]}' > "$SITE/catalog/movie/top.json"
python3 -m http.server 8765 --bind 127.0.0.1 --directory "$SITE" > http.log 2>&1 &
trap 'kill %1 || true' EXIT

UDID=$(xcrun simctl list devices available -j | python3 -c 'import json,sys; d=json.load(sys.stdin)["devices"]; print([x["udid"] for k,v in sorted(d.items(), reverse=True) if "iOS-26" in k for x in v if x["name"].startswith("iPhone")][0])')
xcrun simctl boot "$UDID"
xcrun simctl bootstatus "$UDID" -b
xcrun simctl install "$UDID" "$APP"

launch() {
  BEFORE=$(grep -c "GET /catalog/" http.log || true)
  echo "== $1"
  shift
  PID=$(xcrun simctl launch "$UDID" $ID "$@" | awk '{print $2}')
  # Studený simulátor je pomalý; čeká se až 150 s.
  for _ in $(seq 30); do
    sleep 5
    [ "$(grep -c 'GET /catalog/' http.log || true)" -gt "$BEFORE" ] && break
  done
  sleep 5
  if ! kill -0 "$PID" 2>/dev/null; then
    echo "APPKA SPADLA"
    sleep 15
    for f in ~/Library/Logs/DiagnosticReports/Fuze*.ips; do cp "$f" . ; python3 scripts/crash.py "$f"; done
    exit 1
  fi
  echo "běží"
  # Katalog se vyžádá jen tehdy, když se addon opravdu načetl.
  if [ "$(grep -c 'GET /catalog/' http.log || true)" -le "$BEFORE" ]; then
    echo "KATALOG SE NENAČETL"; grep 'GET /' http.log || true
    xcrun simctl io "$UDID" screenshot fail.png >/dev/null 2>&1
    sips -Z 700 -s format jpeg -s formatOptions 50 fail.png --out fail.jpg >/dev/null
    echo "SCREEN-BEGIN"; base64 -i fail.jpg | fold -w 200; echo "SCREEN-END"
    xcrun simctl spawn "$UDID" log show --last 4m --style compact --predicate 'process == "Fuze"' | grep -iE 'error|fail|fuze:|keychain|-34018' | tail -40 | cut -c1-250
    sample "$PID" 3 -mayDie 2>/dev/null | grep -E 'in Fuze\)' | head -30
    exit 1
  fi
  echo "katalog načten"
  xcrun simctl io "$UDID" screenshot "screen-$RANDOM.png" >/dev/null 2>&1 || true
  xcrun simctl terminate "$UDID" $ID
}

launch "první spuštění s uloženým addonem" -addonURLs '("http://127.0.0.1:8765")'
launch "druhé spuštění" -addonURLs '("http://127.0.0.1:8765")'
launch "třetí spuštění jen s uloženými daty"
grep -o '"GET [^"]*" [0-9]*' http.log
