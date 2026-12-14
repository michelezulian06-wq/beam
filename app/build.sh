#!/bin/zsh
# Compila Beam.app (SwiftUI, senza Xcode: bastano i Command Line Tools) e la
# installa in /Applications. Dentro l'app va una copia di Beam (bin, server,
# extension, skills): è l'hub che l'app avvia.
set -e
cd "$(dirname "$0")"
ROOT=".."
APP="build/Beam.app"
VERSION=$(node -p "require('$ROOT/package.json').version" 2>/dev/null || echo 0.0.0)
# il numero di build dell'app (cambia a ogni compilazione) e l'impronta del codice
# dell'hub (cambia solo se cambia bin/ o server/): l'app riavvia l'hub solo se serve
BUILD=$(date +%Y%m%d%H%M)
HUB=$(node "$ROOT/server/build.js" "$ROOT")
COMMIT=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo "")

rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/beam" build/AppIcon.iconset
swiftc -O -swift-version 5 -parse-as-library main.swift Theme.swift Chat.swift Projects.swift Overview.swift ProfilesUI.swift Connectors.swift Diary.swift Runtime.swift -o "$APP/Contents/MacOS/Beam"

# icona: quella del plugin, in tutte le misure
for s in 16 32 128 256 512; do
  sips -z $s $s "$ROOT/.claude-plugin/icon.png" --out "build/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2)); [ $d -le 1024 ] && sips -z $d $d "$ROOT/.claude-plugin/icon.png" --out "build/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

# la copia di Beam che l'app avvia
cp -R "$ROOT/bin" "$ROOT/server" "$ROOT/extension" "$ROOT/skills" "$ROOT/package.json" "$APP/Contents/Resources/beam/"
cat > "$APP/Contents/Resources/beam/build.json" <<BJ
{"version": "$VERSION", "hub": "$HUB", "app": "$BUILD", "commit": "$COMMIT"}
BJ

cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Beam</string>
<key>CFBundleDisplayName</key><string>Beam</string>
<key>CFBundleIdentifier</key><string>it.farmerbit.beam</string>
<key>CFBundleExecutable</key><string>Beam</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$BUILD</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
</dict></plist>
PL
# Firma con un certificato fisso se c'è ("Beam Local Signing" nel portachiavi
# login): macOS lega i permessi (Accesso completo al disco, cartelle) a
# identificativo + certificato, e restano dopo ogni ricompilazione. Con la firma
# ad-hoc li lega all'impronta del binario: ogni build li perde.
SIGN_ID="${BEAM_SIGN_ID:-Beam Local Signing}"
if security find-identity -p codesigning | grep -q "\"$SIGN_ID\""; then
  codesign --force --deep -s "$SIGN_ID" "$APP"
else
  echo "Attenzione: certificato \"$SIGN_ID\" non trovato, firma ad-hoc (i permessi di macOS andranno ridati dopo ogni build)"
  codesign --force --deep -s - "$APP"
fi

if [ "$1" = "--no-install" ]; then echo "Compilata in app/$APP"; exit 0; fi
# Beam aperta: niente chiusura a metà lavoro. La nuova va in ~/.beam/update e
# Beam si aggiorna da sola quando le chat sono ferme (--now: subito, come prima)
if pgrep -x Beam >/dev/null && [ "$1" != "--now" ]; then
  STAGE="${BEAM_HOME:-$HOME/.beam}/update"
  mkdir -p "$STAGE"
  rm -rf "$STAGE/Beam.app"
  cp -R "$APP" "$STAGE/Beam.app"
  echo "Beam $VERSION (build $BUILD, hub $HUB) pronta: si installa da sola quando le chat sono ferme (o «Installa ora» nella Panoramica)"
  exit 0
fi
pkill -x Beam || true
rm -rf /Applications/Beam.app
cp -R "$APP" /Applications/
rm -rf "${BEAM_HOME:-$HOME/.beam}/update/Beam.app"
echo "Beam $VERSION (build $BUILD, hub $HUB) installata in /Applications"
