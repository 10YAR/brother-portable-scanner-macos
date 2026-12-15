#!/bin/zsh
# Construit « build/Brother Portable Scanner.app »
#
#   - Contents/MacOS/BrotherPortableScanner : interface SwiftUI, native (arm64 ou Intel selon le Mac)
#   - Contents/Helpers/twainscan    : moteur de scan, binaire universel. L'app le lance en
#                                     natif ou en Intel (Rosetta) selon le pilote TWAIN du
#                                     scanner ; celui du Brother DS-720D n'existe qu'en Intel.
#   - Contents/Helpers/novascan     : moteur natif expérimental pour le Brother DS-720D,
#                                     sans pilote ni extension Brother, sans Rosetta.
#   - Contents/Helpers/novaprepared : service d'autorisation facultatif du moteur natif.
#                                     Jamais installé par ce script : seulement depuis
#                                     l'app, à la demande de l'utilisateur.
#   - Contents/Resources/AppIcon.icns : icône de l'app
#   - Contents/Resources/*.lproj    : traductions (français, anglais, espagnol, allemand,
#                                     italien). L'app suit la langue de macOS ; anglais
#                                     pour toute autre langue.
#
# Options (variables d'environnement) :
#   UNIVERSAL=1    interface compilée pour Apple Silicon ET Intel (utilisé pour les releases)
#   VERSION=1.2.0  numéro de version inscrit dans l'app (défaut : 1.0)
#   BUILD_NUMBER=7 numéro de build (défaut : 1)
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
VERSION="${VERSION:-1.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
if [[ "${UNIVERSAL:-0}" == "1" ]]; then
  ARCHS=(arm64 x86_64)
else
  ARCHS=("$(uname -m)")
fi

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
  # Texte de la demande d'accès de macOS (moteur natif) : une traduction par langue.
  plutil -lint -s "$dir/InfoPlist.strings" || { echo "Erreur : $dir/InfoPlist.strings absent ou mal formé." >&2; exit 1; }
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

echo "==> Moteur natif DS-720D (universel : x86_64 + arm64)"
xcrun clang -arch x86_64 -arch arm64 -mmacosx-version-min=11.0 -O2 -fobjc-arc \
  -Wall -Wextra -Wno-unused-parameter \
  Helper/novascan.m \
  -framework Foundation -framework CoreGraphics -framework ImageIO \
  -framework IOKit -framework IOUSBHost \
  -o "$APP/Contents/Helpers/novascan"

echo "==> Service d'autorisation du moteur natif (universel)"
xcrun clang -arch x86_64 -arch arm64 -mmacosx-version-min=11.0 -O2 -fobjc-arc \
  -Wall -Wextra -Wno-unused-parameter \
  Helper/novaprepared.m \
  -framework Foundation -framework IOKit -framework IOUSBHost \
  -o "$APP/Contents/Helpers/novaprepared"

echo "==> Interface SwiftUI (${ARCHS[*]})"
SLICES=()
for arch in "${ARCHS[@]}"; do
  slice="build/.interface-$arch"
  xcrun swiftc -O -swift-version 5 -parse-as-library \
    -target "${arch}-apple-macos${MIN_MACOS}" \
    Sources/*.swift \
    -o "$slice"
  SLICES+=("$slice")
done
if (( ${#SLICES[@]} > 1 )); then
  xcrun lipo -create "${SLICES[@]}" -output "$APP/Contents/MacOS/$EXECUTABLE"
else
  cp "${SLICES[1]}" "$APP/Contents/MacOS/$EXECUTABLE"
fi
rm -f "${SLICES[@]}"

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
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key>
  <array>
$(for l in "${LANGS[@]}"; do echo "    <string>$l</string>"; done)
  </array>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>LSMinimumSystemVersion</key><string>${MIN_MACOS}</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSRemovableVolumesUsageDescription</key><string>The Brother DS-720D scanner presents itself to macOS as a USB drive. The app only talks to the scanner: it does not read or write any file.</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

echo "==> Signature locale (ad hoc)"
codesign --force --sign - "$APP/Contents/Helpers/twainscan"
codesign --force --sign - "$APP/Contents/Helpers/novascan"
codesign --force --sign - --identifier io.github.10yar.BrotherPortableScanner.usbprepare "$APP/Contents/Helpers/novaprepared"
codesign --force --sign - "$APP"

echo
echo "Terminé : $APP (version $VERSION, ${ARCHS[*]})"
echo "Lancer  : open \"$APP\""
