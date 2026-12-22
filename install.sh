#!/bin/bash
# HP 2.1.0 (main window redesigned: switch tiles for Auto profile, GPU clamp fix, Low Power on AC/battery; short labels; 2.0.1: camera extension idle busy-loop fixed; 2.0.0: was CoreMonitor): main monitoring window opened from Applications, HP icon, app moved to /Applications/HP.app.
# 1.3.0: added the "Camera…" window (HP 5MP HD sharpening/noise/scaler controls). Helper unchanged (1.1.1),
# reinstalled only so it restarts and re-reads the client requirement. Run:  sudo bash install.sh
# Based on usb/core-monitor-perf-20261216/install.sh. Installs the rebuilt /Applications/CoreMonitor.app (its bundle
# carries the new helper, so the app cdhash changes) + /Library/PrivilegedHelperTools/local.hp.coremonitor.helper and
# re-pins the client requirement to the new app cdhash. Does NOT touch xegfx-hp-tune.sh, profiles.plist, the owner
# flag, Low Power Mode, NVRAM, boot-args or OCBOOT.
# Backup: /Library/Application Support/CoreMonitor/backup/pre-1.3.0-<ts>/  (rollback.sh restores the newest one)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
[ "$(id -u)" = 0 ] || { echo "run with sudo: sudo bash $0"; exit 1; }
USER_NAME="${SUDO_USER:-$(stat -f %Su /dev/console)}"
TS=$(date +%Y%m%d-%H%M%S)
SUP="/Library/Application Support/CoreMonitor"
BK="$SUP/backup/pre-2.0.0-$TS"
APP_SRC="$HERE/HP.app"
HELPER_SRC="$APP_SRC/Contents/Library/LaunchServices/local.hp.coremonitor.helper"
PLIST_SRC="$APP_SRC/Contents/Resources/local.hp.coremonitor.helper.plist"
HELPER=/Library/PrivilegedHelperTools/local.hp.coremonitor.helper
PLIST=/Library/LaunchDaemons/local.hp.coremonitor.helper.plist
HELPER_111_SHA=a6d0b3c27509ed912422129d70e0a9d33a73453e6cf89b71c8c8a968a27f8d3b

echo "== verifying staged files (SHA256SUMS)"
( cd "$HERE" && shasum -a 256 -c SHA256SUMS --quiet ) || { echo "SHA256SUMS mismatch - aborting"; exit 1; }
codesign --verify --strict --deep "$APP_SRC"

CUR=$(shasum -a 256 "$HELPER" 2>/dev/null | cut -d' ' -f1 || true)
if [ "$CUR" != "$HELPER_111_SHA" ] && [ "${FORCE:-0}" != 1 ]; then
  echo "installed helper sha '$CUR' is not 1.1.1 ($HELPER_111_SHA) - aborting (FORCE=1 to override)"; exit 1
fi

echo "== backup -> $BK"
mkdir -p "$BK"; chmod 755 "$SUP" "$SUP/backup" "$BK"
if [ -d /Applications/HP.app ]; then ditto /Applications/HP.app "$BK/HP.app"; fi
if [ -d /Applications/CoreMonitor.app ]; then ditto /Applications/CoreMonitor.app "$BK/CoreMonitor.app"; fi
for f in "$HELPER" "$PLIST" "$SUP/client-requirement" "$SUP/profiles.plist"; do if [ -f "$f" ]; then cp -p "$f" "$BK/"; fi; done
ls -la "$BK"

echo "== stopping CoreMonitor"
pkill -x CoreMonitor 2>/dev/null || true
sleep 1

echo "== installing app"
rm -rf /Applications/CoreMonitor.app /Applications/HP.app
ditto "$APP_SRC" /Applications/HP.app
chown -R "$USER_NAME":staff /Applications/HP.app 2>/dev/null || true
xattr -dr com.apple.quarantine /Applications/HP.app 2>/dev/null || true

echo "== client requirement (only this exact app build may talk to the helper)"
CDH=$(codesign -dvvv /Applications/HP.app 2>&1 | sed -n 's/^CDHash=//p')
[ -n "$CDH" ] || { echo "could not read the app cdhash"; exit 1; }
printf 'identifier "local.hp.CoreMonitor" and cdhash H"%s"\n' "$CDH" > "$SUP/client-requirement.tmp"
chown root:wheel "$SUP/client-requirement.tmp"; chmod 644 "$SUP/client-requirement.tmp"
mv -f "$SUP/client-requirement.tmp" "$SUP/client-requirement"
echo "   $(cat "$SUP/client-requirement")"

echo "== privileged helper"
launchctl bootout system/local.hp.coremonitor.helper 2>/dev/null || true
install -d -o root -g wheel -m 755 /Library/PrivilegedHelperTools
install -o root -g wheel -m 755 "$HELPER_SRC" "$HELPER"
install -o root -g wheel -m 644 "$PLIST_SRC" "$PLIST"
launchctl bootstrap system "$PLIST"
sleep 1
launchctl print system/local.hp.coremonitor.helper >/dev/null && echo "   helper running"
shasum -a 256 "$HELPER"

echo "== re-registering the camera extension from the new app path"
sudo -u "$USER_NAME" /Applications/HP.app/Contents/MacOS/CoreMonitor --camera-activate || echo "   (activation reported an error; the already-active extension keeps running)"
echo "== starting HP for $USER_NAME"
sudo -u "$USER_NAME" open /Applications/HP.app || true
sleep 7
echo; echo "helper log:"; tail -5 /Library/Logs/CoreMonitor/helper.log 2>/dev/null || true
echo
echo "Expect: 'helper 1.1.1 start: ... debounce=on'. The HP window opens; the menu-bar item stays."
echo "Undo: sudo bash $HERE/rollback.sh"
