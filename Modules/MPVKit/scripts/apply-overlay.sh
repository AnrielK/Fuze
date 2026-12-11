#!/bin/bash
# Přidá vlastní patche Fuze (Modules/MPVKit/patches/<komponenta>/*.patch) na konec sady patchů pro Apple
# v checkoutu mpv-build. Komponenty: mpv, ffmpeg (názvy jako v mpv-build/patches/).
# Použití: apply-overlay.sh <checkout mpv-build>
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
dest="${1:?cesta ke checkoutu mpv-build}"

for dir in "$here"/patches/*/; do
    component="$(basename "$dir")"
    shopt -s nullglob
    patches=("$dir"*.patch)
    shopt -u nullglob
    [ ${#patches[@]} -eq 0 ] && continue
    pool="$dest/patches/$component/pool"
    series="$dest/patches/$component/series.apple"
    test -d "$pool" || { echo "mpv-build nemá komponentu $component" >&2; exit 1; }
    printf '\n# Fuze (Modules/MPVKit/patches/%s)\n' "$component" >> "$series"
    for patch in "${patches[@]}"; do
        name="fuze-$(basename "$patch")"
        cp "$patch" "$pool/$name"
        echo "$name" >> "$series"
        echo "patch $component: $name"
    done
done

python3 "$dest/scripts/patches.py" check
