#!/bin/bash
# Put back the app, helper and client requirement that install.sh saved. Run:  sudo bash rollback.sh [backup folder]
# Without an argument it takes the newest complete backup/pre-2.2.0-*. profiles.plist is left as it is.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run with sudo: sudo bash $0"; exit 1; }
USER_NAME="${SUDO_USER:-$(stat -f %Su /dev/console)}"
SUP="/Library/Application Support/CoreMonitor"
APPS=/Applications
LABEL=local.hp.coremonitor.helper
HELPER="/Library/PrivilegedHelperTools/$LABEL"
PLIST="/Library/LaunchDaemons/$LABEL.plist"

BK="${1:-}"
if [ -z "$BK" ]; then
  for d in "$SUP"/backup/pre-2.2.0-*; do if [ -f "$d/complete" ]; then BK="$d"; fi; done
fi
[ -n "$BK" ] || { echo "no complete backup in $SUP/backup/pre-2.2.0-*, nothing changed"; exit 1; }
APP=""
for a in CoreMonitor.app HP.app; do if [ -d "$BK/$a" ]; then APP="$a"; fi; done
[ -n "$APP" ] || { echo "no app in $BK, nothing changed"; exit 1; }
for f in "$LABEL" "$LABEL.plist" client-requirement; do [ -f "$BK/$f" ] || { echo "$BK/$f is missing, nothing changed"; exit 1; }; done
codesign --verify --strict --deep "$BK/$APP"
CDH=$(codesign -dvvv "$BK/$APP" 2>&1 | sed -n 's/^CDHash=//p')
grep -qF "H\"$CDH\"" "$BK/client-requirement" || { echo "the saved app and client requirement do not belong together, nothing changed"; exit 1; }

echo "== restoring $APP from $BK"
OLD="$APPS/.HP-rollback.new"
rm -rf "$OLD"; ditto "$BK/$APP" "$OLD"
pkill -x CoreMonitor 2>/dev/null || true
launchctl bootout "system/$LABEL" 2>/dev/null || true
for _ in $(seq 1 50); do launchctl print "system/$LABEL" >/dev/null 2>&1 || break; sleep 0.2; done
for _ in $(seq 1 25); do pgrep -x CoreMonitor >/dev/null || break; sleep 0.2; done
rm -rf "$APPS/HP.app" "$APPS/CoreMonitor.app"
mv "$OLD" "$APPS/$APP"
chown -R "$USER_NAME":staff "$APPS/$APP" 2>/dev/null || true
install -o root -g wheel -m 755 "$BK/$LABEL" "$HELPER"
install -o root -g wheel -m 644 "$BK/$LABEL.plist" "$PLIST"
install -o root -g wheel -m 644 "$BK/client-requirement" "$SUP/client-requirement"
launchctl bootstrap system "$PLIST"
sleep 1
launchctl print "system/$LABEL" >/dev/null && echo "   helper running"
sudo -u "$USER_NAME" open "$APPS/$APP" || true
sleep 5
tail -3 /Library/Logs/CoreMonitor/helper.log 2>/dev/null || true
echo "Done. Expect 'helper 1.1.1 start' above."
