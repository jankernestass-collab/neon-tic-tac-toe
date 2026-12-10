#!/bin/bash
# Builds the desktop (Steam) copy of Battleships.
#   ./build.sh [win|linux]   → dist/Battleships-<platform>/  and  dist/Battleships-<platform>.zip
# Needs the Electron zip for that platform from https://github.com/electron/electron/releases
set -euo pipefail
PLAT=${1:-win}; V=v45.5.0
HERE=$(cd "$(dirname "$0")" && pwd); DL=${DL:-/tmp/desk/dl}; DIST=${DIST:-$HERE/dist}
case $PLAT in win) EZ=electron-$V-win32-x64.zip;; linux) EZ=electron-$V-linux-x64.zip;; *) echo "win or linux"; exit 1;; esac
[ -f "$DL/$EZ" ] || { mkdir -p "$DL"; curl -sSL -o "$DL/$EZ" "https://github.com/electron/electron/releases/download/$V/$EZ"; }
OUT=$DIST/Battleships-$PLAT; rm -rf "$OUT" "$OUT.zip"; mkdir -p "$OUT"
unzip -q "$DL/$EZ" -d "$OUT"
if [ $PLAT = win ]; then mv "$OUT/electron.exe" "$OUT/Battleships.exe"; else mv "$OUT/electron" "$OUT/Battleships"; fi
rm -f "$OUT/resources/default_app.asar"
find "$OUT/locales" -type f ! -name "en-US.pak" -delete     # the game is in English: keep only that language pack
APP=$OUT/resources/app; mkdir -p "$APP/game/fonts"
cp "$HERE"/{main.js,preload.js,package.json,icon.png} "$APP/"
cp "$HERE"/fonts/* "$APP/game/fonts/"
cp -r "$HERE/../assets" "$APP/game/assets"          # the game's art
# the game, with its font packed inside so it starts without the internet
python3 - "$HERE/../index.html" "$APP/game/index.html" <<'PY'
import sys
s = open(sys.argv[1], encoding="utf-8").read()
old = '<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Black+Ops+One&display=swap">'
assert s.count(old) == 1
s = s.replace(old, "<style>@font-face{font-family:'Black Ops One';src:url(fonts/BlackOpsOne-Regular.ttf) format('truetype');font-display:swap}</style>")
open(sys.argv[2], "w", encoding="utf-8").write(s)
PY
(cd "$DIST" && zip -qr -9 "Battleships-$PLAT.zip" "Battleships-$PLAT")
echo "built $OUT ($(du -sh "$OUT" | cut -f1)), zip $(du -h "$OUT.zip" | cut -f1)"
