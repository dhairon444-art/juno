#!/bin/zsh
# Build Juno.app from the command line (no Xcode project needed).
#   ./build.sh            -> builds macos/Juno/build/Juno.app
#   ./build.sh --install  -> also copies it to /Applications/Juno.app
# Environment: JUNO_PYTHON (mlx-audio/mlx-lm venv; default ~/Library/Application Support/Juno/venv-smart)
#              JUNO_SIGN_IDENTITY (- for ad hoc preview builds without Keychain access)
#              JUNO_BUNDLE_ID (default local.personaplex.juno; macOS permissions are
#              tied to it: a new one asks again for mic, screen, Reminders, Calendar and Automation)
set -euo pipefail
# SwiftUI macros (@State) need the full Xcode toolchain, not just the Command Line Tools.
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
HERE="${0:A:h}"
REPO="${HERE:h:h}"
BUILD="$HERE/build"
APP="$BUILD/Juno.app"
JUNO_PYTHON="${JUNO_PYTHON:-$HOME/Library/Application Support/Juno/venv-smart/bin/python}"
BUNDLE_ID="${JUNO_BUNDLE_ID:-local.personaplex.juno}"   # one line to change the bundle identifier

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/server"

echo "==> Compiling Swift"
xcrun swiftc -O -parse-as-library -target arm64-apple-macos14.0 \
  -o "$APP/Contents/MacOS/Juno" "$HERE"/Sources/*.swift \
  -framework AppKit -framework SwiftUI -framework WebKit -framework AVFoundation -framework ScreenCaptureKit -framework Vision -framework SceneKit -framework ServiceManagement

echo "==> Resources"
sed -e "s#__JUNO_PYTHON__#${JUNO_PYTHON}#" -e "s#__BUNDLE_ID__#${BUNDLE_ID}#" "$HERE/Resources/Info.plist" > "$APP/Contents/Info.plist"
cp -R "$HERE/Resources/ui" "$APP/Contents/Resources/ui"
cp "$HERE"/server/*.py "$APP/Contents/Resources/server/"
cp "$HERE/Resources/personas.json" "$HERE/Resources/professionals.json" "$HERE/Resources/voices.json" "$APP/Contents/Resources/"
cp "$HERE/Resources/catalog.json" "$APP/Contents/Resources/catalog.json"
cp -R "$HERE/Resources/models" "$APP/Contents/Resources/models"   # Silero VAD (MIT), music-tolerant barge-in
cp -R "$HERE/Resources/voices" "$APP/Contents/Resources/voices"   # v0.9.2: the fixed Breeze reference voices
cp "$HERE/tools/build_catalog.py" "$APP/Contents/Resources/server/build_catalog.py"
# macOS system voices (Premium / Enhanced) for the engine: a small helper, signed with the app below.
xcrun swiftc -O -target arm64-apple-macos14.0 -o "$APP/Contents/Resources/juno-say" "$HERE/tools/juno_say.swift" -framework AVFoundation

echo "==> Icon"
ICONSET="$BUILD/AppIcon.iconset"
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
mkdir -p "$BUILD/iconsrc" && cp "$HERE/make_icon.swift" "$BUILD/iconsrc/main.swift"
xcrun swiftc -O -target arm64-apple-macos14.0 -o "$BUILD/make_icon" "$BUILD/iconsrc/main.swift" "$HERE/Sources/Theme.swift" \
  -framework AppKit -framework SwiftUI
"$BUILD/make_icon" "$BUILD/icon_1024.png" aurora
for s in 16 32 128 256 512; do
  sips -z $s $s "$BUILD/icon_1024.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2))
  sips -z $d $d "$BUILD/icon_1024.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# A stable local identity keeps macOS permissions (Screen Recording, Calendar...) across rebuilds.
# Create it once with ./make_signing_identity.sh; without it, Juno is signed ad hoc.
IDENTITY="${JUNO_SIGN_IDENTITY:-Juno Local Code Signing}"
if [[ -z "${JUNO_SIGN_IDENTITY:-}" ]] && ! security find-certificate -c "$IDENTITY" >/dev/null 2>&1 && security find-certificate -c "Air Local Code Signing" >/dev/null 2>&1; then
  IDENTITY="Air Local Code Signing"   # legacy Air path - keep: the identity from before the rename, until ./make_signing_identity.sh runs
fi
if [[ "$IDENTITY" != "-" ]] && security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
  echo "==> Signing ($IDENTITY)"
  codesign --force --deep --sign "$IDENTITY" "$APP"
else
  echo "==> Signing (ad hoc; run ./make_signing_identity.sh to keep permissions across rebuilds)"
  codesign --force --deep --sign - "$APP"
fi

if [[ "${1:-}" == "--install" ]]; then
  echo "==> Installing to /Applications/Juno.app"
  if pgrep -x Juno >/dev/null; then echo "Quit Juno first."; exit 1; fi
  rm -rf /Applications/Juno.app
  cp -R "$APP" /Applications/Juno.app
  touch /Applications/Juno.app
fi
echo "Built $APP"
