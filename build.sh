#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

APP=build/KBLock.app
HELPER="$APP/Contents/Resources/kblock-helper"
APPBIN="$APP/Contents/MacOS/KBLock"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# 只在源码变化时重编助手。助手二进制一变，TCC「输入监控」授权就会失效，
# 所以要尽量保持它不变。
if [ ! -x "$HELPER" ] || [ Sources/helper.swift -nt "$HELPER" ]; then
    echo "==> 编译后台助手"
    swiftc -O Sources/helper.swift -o "$HELPER" \
        -framework IOKit -framework Foundation
    # 只对助手自身签名一次；后续 --deep 会重签它并改变 cdhash
    codesign --force --sign - "$HELPER" >/dev/null 2>&1 || true
else
    echo "==> 后台助手未变化，跳过编译"
fi

if [ ! -x "$APPBIN" ] || [ Sources/main.swift -nt "$APPBIN" ]; then
    echo "==> 编译菜单栏应用"
    swiftc -O Sources/main.swift -o "$APPBIN" \
        -framework AppKit -framework Foundation
else
    echo "==> 应用未变化，跳过编译"
fi

cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Scripts/install-helper.sh Scripts/uninstall-helper.sh "$APP/Contents/Resources/"
chmod +x "$HELPER" \
         "$APP/Contents/Resources/install-helper.sh" \
         "$APP/Contents/Resources/uninstall-helper.sh"

# 注意：不要用 --deep，否则会重签嵌套的助手，cdhash 变化导致授权失效
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "==> 完成: $APP"
shasum -a 256 "$HELPER" | awk '{print "    helper sha256: "$1}'
