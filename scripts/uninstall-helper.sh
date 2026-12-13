#!/bin/bash
# Removes the fan helper, hands the fans back to macOS and turns sleep back on if Zephyr had switched it off.
set -euo pipefail
LABEL="app.zephyr.Zephyr.helper"
MARKER="/var/db/app.zephyr.Zephyr.keepawake"

# Stopping the helper is what restores the fans, so nothing is deleted until it is confirmed gone.
if launchctl print "system/$LABEL" >/dev/null 2>&1; then
    sudo launchctl bootout "system/$LABEL" || true
    for _ in $(seq 40); do launchctl print "system/$LABEL" >/dev/null 2>&1 || break; sleep 0.5; done
    if launchctl print "system/$LABEL" >/dev/null 2>&1; then
        echo "The helper didn't stop, so nothing was removed. Quit Zephyr, restart the Mac and run this again." >&2
        exit 1
    fi
fi
if [ -f "$MARKER" ]; then
    sudo pmset -a disablesleep 0
    sudo rm -f "$MARKER"
fi
sudo rm -f "/Library/LaunchDaemons/$LABEL.plist" "/Library/PrivilegedHelperTools/$LABEL"
echo "Helper removed."
