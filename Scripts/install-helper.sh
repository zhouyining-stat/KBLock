#!/bin/sh
# 以 root 运行：安装 kblock-helper 为 LaunchDaemon
set -eu

HELPER_SRC="${1:?usage: install-helper.sh <path-to-kblock-helper>}"
HELPER_DST=/Library/PrivilegedHelperTools/com.kblock.helper
PLIST=/Library/LaunchDaemons/com.kblock.helper.plist
LOG=/var/log/kblock.log

mkdir -p /Library/PrivilegedHelperTools
cp "$HELPER_SRC" "$HELPER_DST"
chown root:wheel "$HELPER_DST"
chmod 755 "$HELPER_DST"

cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.kblock.helper</string>
    <key>ProgramArguments</key>
    <array>
        <string>$HELPER_DST</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>$LOG</string>
    <key>StandardErrorPath</key>
    <string>$LOG</string>
</dict>
</plist>
PLISTEOF

chown root:wheel "$PLIST"
chmod 644 "$PLIST"

launchctl bootout system/com.kblock.helper >/dev/null 2>&1 || true
launchctl bootstrap system "$PLIST"
launchctl enable system/com.kblock.helper

echo "kblock helper installed"
