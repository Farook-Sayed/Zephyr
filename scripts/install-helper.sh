#!/bin/bash
# Installs Zephyr's fan helper as a system launch daemon. Needs your admin password.
# Use this when the app is signed ad-hoc (no developer certificate), where SMAppService can't register it.
# An ad-hoc helper trusts only the exact build it was installed from: run this again after every rebuild or update.
set -euo pipefail
APP="${1:-/Applications/Zephyr.app}"
LABEL="app.zephyr.Zephyr.helper"
DEST="/Library/PrivilegedHelperTools/$LABEL"
PLIST="/Library/LaunchDaemons/$LABEL.plist"

APP="$(cd "$APP" 2>/dev/null && pwd)" || { echo "Can't find the app — pass the path to Zephyr.app as the first argument."; exit 1; }
HELPER_SRC="$APP/Contents/MacOS/ZephyrHelper"
[ -x "$HELPER_SRC" ] || { echo "Can't find $HELPER_SRC — pass the path to Zephyr.app as the first argument."; exit 1; }
codesign --verify --deep --strict "$APP" || { echo "The app's signature doesn't verify, so it was not installed."; exit 1; }

# The plist is built and checked before anything running is touched. plutil escapes whatever the path contains.
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
NEW="$WORK/$LABEL.plist"
plutil -create xml1 "$NEW"
plutil -insert Label -string "$LABEL" "$NEW"
plutil -insert ProgramArguments -array "$NEW"
plutil -insert ProgramArguments -string "$DEST" -append "$NEW"
# Read by the 1.0 helper, which pins the app's path; later helpers pin the code hashes below.
plutil -insert ProgramArguments -string "--app" -append "$NEW"
plutil -insert ProgramArguments -string "$APP/Contents/MacOS/Zephyr" -append "$NEW"
HASHES=0
# One hash per architecture in the app. Asked of codesign, which every Mac has; lipo comes with Apple's developer tools.
for ARCH in arm64 x86_64; do
    HASH=$(codesign -d -vvv --arch "$ARCH" "$APP" 2>&1 | sed -n 's/^CDHash=//p') || true
    [ -n "$HASH" ] || continue
    plutil -insert ProgramArguments -string "--cdhash" -append "$NEW"
    plutil -insert ProgramArguments -string "$HASH" -append "$NEW"
    HASHES=$((HASHES + 1))
done
[ "$HASHES" -gt 0 ] || { echo "Couldn't read the app's code hash."; exit 1; }
plutil -insert MachServices -dictionary "$NEW"
plutil -insert "MachServices.${LABEL//./\\.}" -bool YES "$NEW"
plutil -insert RunAtLoad -bool YES "$NEW"
plutil -insert KeepAlive -bool YES "$NEW"
plutil -lint "$NEW" >/dev/null

echo "Installing $LABEL for $APP (you'll be asked for your password)…"
if launchctl print "system/$LABEL" >/dev/null 2>&1; then
    sudo launchctl bootout "system/$LABEL" || true
    for _ in $(seq 40); do launchctl print "system/$LABEL" >/dev/null 2>&1 || break; sleep 0.5; done
    if launchctl print "system/$LABEL" >/dev/null 2>&1; then
        echo "The running helper didn't stop, so nothing was replaced. Restart the Mac and run this again."; exit 1
    fi
fi
sudo mkdir -p /Library/PrivilegedHelperTools
sudo install -m 755 -o root -g wheel "$HELPER_SRC" "$DEST"
sudo install -m 644 -o root -g wheel "$NEW" "$PLIST"
sudo launchctl bootstrap system "$PLIST"
echo "Done. Reopen Zephyr — fan control is now available."
