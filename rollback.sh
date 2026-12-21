#!/bin/bash
# Restore the CoreMonitor app + helper 1.1.1 saved by install.sh (newest backup/pre-2.0.0-*). Run: sudo bash rollback.sh
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run with sudo: sudo bash $0"; exit 1; }
USER_NAME="${SUDO_USER:-$(stat -f %Su /dev/console)}"
SUP="/Library/Application Support/CoreMonitor"
BK=$(ls -d "$SUP"/backup/pre-2.0.0-* 2>/dev/null | sort | tail -1)
[ -n "$BK" ] && [ -f "$BK/local.hp.coremonitor.helper" ] && [ -d "$BK/CoreMonitor.app" ] || { echo "no backup in $SUP/backup/pre-2.0.0-*"; exit 1; }
echo "== restoring from $BK"
pkill -x CoreMonitor 2>/dev/null || true
sleep 1
launchctl bootout system/local.hp.coremonitor.helper 2>/dev/null || true
rm -rf /Applications/HP.app /Applications/CoreMonitor.app
ditto "$BK/CoreMonitor.app" /Applications/CoreMonitor.app
chown -R "$USER_NAME":staff /Applications/CoreMonitor.app 2>/dev/null || true
install -o root -g wheel -m 755 "$BK/local.hp.coremonitor.helper" /Library/PrivilegedHelperTools/local.hp.coremonitor.helper
install -o root -g wheel -m 644 "$BK/local.hp.coremonitor.helper.plist" /Library/LaunchDaemons/local.hp.coremonitor.helper.plist
install -o root -g wheel -m 644 "$BK/client-requirement" "$SUP/client-requirement"
launchctl bootstrap system /Library/LaunchDaemons/local.hp.coremonitor.helper.plist
sleep 1
shasum -a 256 /Library/PrivilegedHelperTools/local.hp.coremonitor.helper   # 1.1.1 = a6d0b3c2...
sudo -u "$USER_NAME" open /Applications/CoreMonitor.app || true
sleep 7; tail -3 /Library/Logs/CoreMonitor/helper.log 2>/dev/null || true
echo "Expect 'helper 1.1.1 start'. profiles.plist was not changed (backup copy: $BK/profiles.plist)."
