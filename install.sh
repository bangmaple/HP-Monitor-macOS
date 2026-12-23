#!/bin/bash
# Install HP 2.2.1 (helper 1.1.2) over HP 2.2.0 (helper 1.1.1). Run:  sudo bash install.sh
# Changes: /Applications/HP.app, the helper, its client requirement (pinned to this app's cdhash) and a helper restart.
# The camera extension (2.1.0 build 14) is the same bytes as in 2.2.0.
# Does not touch profiles.plist, xegfx-hp-tune.sh, the owner flag, Low Power Mode, NVRAM, boot-args or OCBOOT.
# Backup: /Library/Application Support/CoreMonitor/backup/pre-2.2.1-<time>/   Undo: sudo bash rollback.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
[ "$(id -u)" = 0 ] || { echo "run with sudo: sudo bash $0"; exit 1; }
USER_NAME="${SUDO_USER:-$(stat -f %Su /dev/console)}"
SUP="/Library/Application Support/CoreMonitor"
APPS=/Applications
LABEL=local.hp.coremonitor.helper
HELPER="/Library/PrivilegedHelperTools/$LABEL"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
APP_SRC="$HERE/HP.app"
HELPER_SRC="$APP_SRC/Contents/Library/LaunchServices/$LABEL"
PLIST_SRC="$APP_SRC/Contents/Resources/$LABEL.plist"
HELPER_111_SHA=a6d0b3c27509ed912422129d70e0a9d33a73453e6cf89b71c8c8a968a27f8d3b
sha() { shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1 || true; }

echo "== checking the kit"
( cd "$HERE" && shasum -a 256 -c SHA256SUMS --quiet ) || { echo "SHA256SUMS mismatch, nothing changed"; exit 1; }
codesign --verify --strict --deep "$APP_SRC"
CDH=$(codesign -dvvv "$APP_SRC" 2>&1 | sed -n 's/^CDHash=//p')
[ -n "$CDH" ] || { echo "could not read the app cdhash, nothing changed"; exit 1; }
CUR=$(sha "$HELPER")
if [ "$CUR" != "$HELPER_111_SHA" ] && [ "$CUR" != "$(sha "$HELPER_SRC")" ] && [ "${FORCE:-0}" != 1 ]; then
  echo "installed helper sha '$CUR' is neither 1.1.1 nor this kit's, nothing changed (FORCE=1 to install anyway)"; exit 1
fi

echo "== copying the new app next to the old one"
NEW="$APPS/.HP-2.2.1.new"
rm -rf "$NEW"; ditto "$APP_SRC" "$NEW"
codesign --verify --strict --deep "$NEW"

if [ "$(sha "$APPS/HP.app/Contents/MacOS/CoreMonitor")" = "$(sha "$APP_SRC/Contents/MacOS/CoreMonitor")" ]; then
  echo "== this build is already installed: keeping the earlier backup"
else
  BK="$SUP/backup/pre-2.2.1-$(date +%Y%m%d-%H%M%S)"
  echo "== backup: $BK"
  mkdir -p "$BK"; chmod 755 "$SUP" "$SUP/backup" "$BK"
  for a in HP.app CoreMonitor.app; do if [ -d "$APPS/$a" ]; then ditto "$APPS/$a" "$BK/$a"; fi; done
  for f in "$HELPER" "$PLIST" "$SUP/client-requirement" "$SUP/profiles.plist"; do if [ -f "$f" ]; then cp -p "$f" "$BK/"; fi; done
  touch "$BK/complete"
fi
trap 'echo; echo "Install stopped early. To go back: sudo bash $HERE/rollback.sh"' ERR

echo "== stopping HP and the helper"
pkill -x CoreMonitor 2>/dev/null || true
launchctl bootout "system/$LABEL" 2>/dev/null || true
for _ in $(seq 1 50); do launchctl print "system/$LABEL" >/dev/null 2>&1 || break; sleep 0.2; done
for _ in $(seq 1 25); do pgrep -x CoreMonitor >/dev/null || break; sleep 0.2; done

echo "== installing the app"
rm -rf "$APPS/CoreMonitor.app" "$APPS/HP.app"
mv "$NEW" "$APPS/HP.app"
chown -R "$USER_NAME":staff "$APPS/HP.app" 2>/dev/null || true
xattr -dr com.apple.quarantine "$APPS/HP.app" 2>/dev/null || true

echo "== allowing only this app build to use the helper"
printf 'identifier "local.hp.CoreMonitor" and cdhash H"%s"\n' "$CDH" > "$SUP/client-requirement.tmp"
chown root:wheel "$SUP/client-requirement.tmp"; chmod 644 "$SUP/client-requirement.tmp"
mv -f "$SUP/client-requirement.tmp" "$SUP/client-requirement"

echo "== starting the helper"
install -d -o root -g wheel -m 755 "$(dirname "$HELPER")"
install -o root -g wheel -m 755 "$HELPER_SRC" "$HELPER"
install -o root -g wheel -m 644 "$PLIST_SRC" "$PLIST"
launchctl bootstrap system "$PLIST"
sleep 1
launchctl print "system/$LABEL" >/dev/null && echo "   helper running"

echo "== camera extension"
sudo -u "$USER_NAME" "$APPS/HP.app/Contents/MacOS/CoreMonitor" --camera-activate || echo "   activation reported an error; the extension that is already active keeps running"
echo "== opening HP for $USER_NAME"
sudo -u "$USER_NAME" open "$APPS/HP.app" || true
sleep 5
tail -3 /Library/Logs/CoreMonitor/helper.log 2>/dev/null || true
echo "Done. Expect 'helper 1.1.2 start' above. Undo: sudo bash $HERE/rollback.sh"
