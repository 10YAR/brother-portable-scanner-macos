#!/bin/zsh
# Régénère Resources/AppIcon.icns à partir du dessin de Tools/make_icon.swift.
# À relancer seulement si le dessin change ; build.sh se contente de copier le .icns.

set -euo pipefail
cd "$(dirname "$0")/.."

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
SET="$WORK/AppIcon.iconset"
mkdir -p "$SET" Resources

swift Tools/make_icon.swift "$WORK/icon-1024.png"

for s in 16 32 128 256 512; do
  sips -z $s $s "$WORK/icon-1024.png" --out "$SET/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2))
  sips -z $d $d "$WORK/icon-1024.png" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done

iconutil -c icns "$SET" -o Resources/AppIcon.icns
cp "$WORK/icon-1024.png" Resources/AppIcon.png
echo "Icône : Resources/AppIcon.icns (aperçu : Resources/AppIcon.png)"
