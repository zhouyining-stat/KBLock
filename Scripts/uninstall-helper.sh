#!/bin/sh
# 以 root 运行：卸载 kblock-helper
set -u

PLIST=/Library/LaunchDaemons/com.kblock.helper.plist
HELPER=/Library/PrivilegedHelperTools/com.kblock.helper
SOCK=/var/run/kblock.sock
LOG=/var/log/kblock.log

launchctl bootout system/com.kblock.helper >/dev/null 2>&1 || true
rm -f "$PLIST" "$HELPER" "$SOCK" "$LOG"
echo "kblock helper removed"
