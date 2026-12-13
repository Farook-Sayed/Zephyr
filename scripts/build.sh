#!/bin/bash
# Usage: scripts/build.sh [adhoc|signed]
#   adhoc  (default) – no certificate needed; fine for you and for testers who run scripts/install-helper.sh
#   signed           – uses the Team set in Config/Local.xcconfig (Apple Development or Developer ID)
set -euo pipefail
cd "$(dirname "$0")/.."
MODE="${1:-adhoc}"
case "$MODE" in adhoc|signed) ;; *) echo "Unknown mode '$MODE' (use adhoc or signed)." >&2; exit 2 ;; esac
command -v xcodegen >/dev/null && xcodegen generate >/dev/null
ARGS=(-project Zephyr.xcodeproj -scheme Zephyr -configuration Release -derivedDataPath build)
if [ "$MODE" = adhoc ]; then ARGS+=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=); fi
xcodebuild "${ARGS[@]}" build | grep -E "error:|warning: |BUILD" || [ "${PIPESTATUS[0]}" -eq 0 ]
APP="build/Build/Products/Release/Zephyr.app"
if [ "$MODE" = signed ]; then
    for BINARY in "$APP" "$APP/Contents/MacOS/ZephyrHelper" "$APP/Contents/MacOS/ZephyrUsage"; do
        TEAM=$(codesign -dv "$BINARY" 2>&1 | sed -n 's/^TeamIdentifier=//p')
        if [ -z "$TEAM" ] || [ "$TEAM" = "not set" ]; then
            echo "Signed build requested, but $BINARY has no Team ID. Set DEVELOPMENT_TEAM and CODE_SIGN_IDENTITY in Config/Local.xcconfig." >&2
            exit 1
        fi
    done
fi
echo "Built: $APP"
