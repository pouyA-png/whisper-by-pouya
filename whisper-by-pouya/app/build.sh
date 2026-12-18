#!/bin/zsh
# Builds and signs the menu-bar app (default ~/Applications/FnDiktat.app).
set -e
cd ${0:A:h}
APP=${FND_APP:-$HOME/Applications/FnDiktat.app}
CERT_NAME=${FND_CERT_NAME:-FnDiktat Signing}
KC=${FND_KEYCHAIN:-$HOME/Library/Keychains/fndiktat.keychain-db}

mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
swiftc -O -swift-version 5 main.swift Overlay.swift Learner.swift -o $APP/Contents/MacOS/FnDiktat \
  -framework Cocoa -framework AVFoundation -framework ApplicationServices -framework NaturalLanguage
cat > $APP/Contents/Info.plist <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.pouya.fndiktat</string>
  <key>CFBundleName</key><string>FnDiktat</string>
  <key>CFBundleExecutable</key><string>FnDiktat</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.1</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>FnDiktat nimmt auf, solange du die Fn-Taste hältst.</string>
</dict></plist>
PL
# Fixed self-signed identity (made by setup.sh): macOS keeps the permissions across rebuilds.
[[ -f .keychain-pass ]] && security unlock-keychain -p "$(cat .keychain-pass)" $KC
HASH=$(security find-identity -p codesigning $KC 2>/dev/null | awk -v n="\"$CERT_NAME\"" 'index($0, n) {print $2; exit}')
if [[ -z $HASH ]]; then
  echo "Signatur-Zertifikat \"$CERT_NAME\" fehlt: erst setup.sh ausführen." >&2; exit 1
fi
codesign --force -s $HASH --identifier com.pouya.fndiktat $APP
echo built $APP
