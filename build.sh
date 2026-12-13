#!/bin/zsh
# Construit « build/Brother Portable Scanner.app »
#
#   - Contents/MacOS/BrotherPortableScanner : interface SwiftUI, native (arm64 ou Intel selon le Mac)
#   - Contents/Helpers/twainscan    : moteur de scan, binaire universel. L'app le lance en
#                                     natif ou en Intel (Rosetta) selon le pilote TWAIN du
#                                     scanner ; celui du Brother DS-720D n'existe qu'en Intel.
#   - Contents/Resources/AppIcon.icns : icône de l'app
#   - Contents/Resources/*.lproj    : traductions (français, anglais, espagnol, allemand,
#                                     italien). L'app suit la langue de macOS ; anglais
#                                     pour toute autre langue.
#
# Prérequis : Xcode ou les Command Line Tools (xcode-select --install).
# Rien n'est installé ni modifié en dehors du dossier build/.

set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Brother Portable Scanner"
EXECUTABLE="BrotherPortableScanner"
BUNDLE_ID="io.github.10yar.BrotherPortableScanner"
APP="build/$APP_NAME.app"
MIN_MACOS="14.0"
ARCH="$(uname -m)"

for tool in clang swiftc codesign; do
  if ! xcrun --find "$tool" >/dev/null 2>&1; then
    echo "Erreur : « $tool » introuvable. Installez Xcode ou lancez : xcode-select --install" >&2
    exit 1
  fi
done

echo "==> Nettoyage"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"

echo "==> Traductions"
# Chaque langue doit contenir exactement les mêmes textes que le français.
string_keys() { sed -n 's/^"\(.*\)" = ".*";$/\1/p' "$1" | sort; }
LANGS=()
for dir in Resources/*.lproj; do
  lang="${dir:t:r}"
  file="$dir/Localizable.strings"
  plutil -lint -s "$file" || { echo "Erreur : $file est mal formé." >&2; exit 1; }
  if ! diff <(string_keys Resources/fr.lproj/Localizable.strings) <(string_keys "$file") >/dev/null; then
    echo "Erreur : $file n'a pas les mêmes textes que le français :" >&2
    diff <(string_keys Resources/fr.lproj/Localizable.strings) <(string_keys "$file") >&2 || true
    exit 1
  fi
  cp -R "$dir" "$APP/Contents/Resources/"
  LANGS+=("$lang")
done
echo "    ${LANGS[*]}"

echo "==> Icône"
# Dessin dans Tools/make_icon.swift ; pour le régénérer : ./Tools/make_icon.sh
if [[ -f Resources/AppIcon.icns ]]; then
  cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
else
  echo "    (Resources/AppIcon.icns absent : icône générique. Lancez ./Tools/make_icon.sh)"
fi

echo "==> Moteur de scan (universel : x86_64 + arm64)"
xcrun clang -arch x86_64 -arch arm64 -mmacosx-version-min=11.0 -O2 -fobjc-arc \
  -Wall -Wno-deprecated-declarations \
  Helper/twainscan.m \
  -framework Cocoa -framework CoreServices -framework ImageIO -framework TWAIN \
  -o "$APP/Contents/Helpers/twainscan"

echo "==> Interface SwiftUI ($ARCH)"
xcrun swiftc -O -swift-version 5 -parse-as-library \
  -target "${ARCH}-apple-macos${MIN_MACOS}" \
  Sources/*.swift \
  -o "$APP/Contents/MacOS/$EXECUTABLE"

echo "==> Info.plist"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleExecutable</key><string>${EXECUTABLE}</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key>
  <array>
$(for l in "${LANGS[@]}"; do echo "    <string>$l</string>"; done)
  </array>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>LSMinimumSystemVersion</key><string>${MIN_MACOS}</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

echo "==> Signature locale (ad hoc)"
codesign --force --sign - "$APP/Contents/Helpers/twainscan"
codesign --force --sign - "$APP"

echo
echo "Terminé : $APP"
echo "Lancer  : open \"$APP\""
