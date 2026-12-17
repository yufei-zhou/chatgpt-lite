#!/bin/zsh
# Builds ChatGPT Lite.app, signs it with the local development identity and (with --install) copies it to
# ~/Applications. Only the Swift package and its product are still called Ask.
# Without that identity in the Keychain the app is signed ad hoc; REQUIRE_SIGNING=1 (used by release.sh) refuses to.
# UNIVERSAL=1 builds for Apple silicon and Intel.
set -euo pipefail
cd "${0:A:h}"

NAME="ChatGPT Lite"
IDENTITY="${ASK_SIGN_IDENTITY:-ClairRoute Local Development}"
CONFIG="${ASK_CONFIG:-release}"
APP="build/$NAME.app"
ARCHS=()
[[ "${UNIVERSAL:-}" == 1 ]] && ARCHS=(--arch arm64 --arch x86_64)
if ! security find-identity -p codesigning | grep -q "\"$IDENTITY\""; then
    [[ "${REQUIRE_SIGNING:-}" == 1 ]] && { echo "signing identity \"$IDENTITY\" not found"; exit 1; }
    IDENTITY="-"
fi

# A failed compile must stop here: an executable left by an earlier build would otherwise be packaged as if new.
LOG="$(/usr/bin/mktemp)"
if ! swift build -c "$CONFIG" "${ARCHS[@]}" --product Ask > "$LOG" 2>&1; then
    grep -v '^\[' "$LOG" || true
    /bin/rm -f "$LOG"
    echo "build failed"
    exit 1
fi
grep -v '^\[' "$LOG" || true
/bin/rm -f "$LOG"
BIN="$(swift build -c "$CONFIG" "${ARCHS[@]}" --product Ask --show-bin-path)/Ask"
[[ -x "$BIN" ]] || { echo "build failed"; exit 1; }

/bin/rm -rf "$APP"
/bin/mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
/bin/cp "$BIN" "$APP/Contents/MacOS/$NAME"
/bin/cp Resources/Info.plist "$APP/Contents/Info.plist"
/bin/cp -R Resources/web Resources/prompt "$APP/Contents/Resources/"
[[ -f Resources/AppIcon.icns ]] && /bin/cp Resources/AppIcon.icns "$APP/Contents/Resources/"

/usr/bin/codesign --force --deep --options runtime --timestamp=none -s "$IDENTITY" "$APP"
/usr/bin/codesign --verify --strict "$APP"
echo "built $APP"

if [[ "${1:-}" == "--install" ]]; then
    DEST="$HOME/Applications/$NAME.app"
    /bin/mkdir -p "$HOME/Applications"
    /usr/bin/pkill -x "$NAME" 2>/dev/null && sleep 0.5 || true
    /bin/rm -rf "$DEST"
    /usr/bin/ditto "$APP" "$DEST"
    echo "installed $DEST"
fi
