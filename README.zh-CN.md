# KBLock

<p align="center"><img src="docs/icon.png" width="128" alt="KBLock icon"></p>

[English](README.md) · **简体中文**

一个 macOS 菜单栏小工具：**暂时禁用 MacBook 自带键盘，同时继续使用蓝牙 / 外接键盘**。

适合把笔记本外接显示器、用蓝牙键盘工作的场景——笔记本键盘不再响应误触，触控板、Touch ID、电源键不受影响。

- 菜单栏一键屏蔽 / 恢复
- 只禁用**内置键盘**，蓝牙键盘、USB 键盘完全不受影响
- 锁屏、睡眠、切换用户、外接键盘断开时自动恢复，避免把自己锁在门外
- 没有外接键盘也能屏蔽内置键盘（默认限时 5 分钟自动恢复，可不靠键盘解除）
- 可选定时恢复（5/10/15/30/60 分钟，默认关闭）
- 无需内核扩展，不使用 CGEventTap，不吞掉所有键盘事件

> 实现方式：一个 root 后台助手通过 IOKit `kIOHIDOptionsTypeSeizeDevice` 独占 Apple 内置键盘设备，事件在 HID 层被丢弃。独占需要管理员权限和「输入监控」授权（macOS 的 TCC 限制，root 也不能豁免）。

## 界面

菜单栏图标只有三种形态，不带文字：

| 图标 | 含义 |
|---|---|
| 空心键盘 | 内置键盘正常 |
| 实心键盘 | 内置键盘已屏蔽 |
| 警告三角 | 需要修复（助手未安装 / 未响应 / 需更新 / 缺授权） |

菜单：

```
内置键盘已屏蔽 · 剩余 9:59
外接键盘：MX Keys Mini B
────────────────────────
恢复内置键盘              ⌘B
自动恢复：关闭            ▸
────────────────────────
退出 KBLock               ⌘Q
```

- 倒计时只在菜单里显示，菜单栏不跳动。
- 「卸载后台助手…」需要按住 `⌥` 打开菜单才出现。

## 系统要求

- macOS 11 或更新（在 macOS 14 / Apple Silicon 上开发和测试）
- Intel 与 Apple Silicon 均可
- 首次安装后台助手需要管理员密码
- 首次屏蔽需要在「系统设置 → 隐私与安全性 → 输入监控」中授权 `kblock-helper`

## 安装

### 从 Release 下载

1. 下载最新的 `KBLock-x.y.z.zip`，解压后把 `KBLock.app` 拖进「应用程序」。
2. 打开 KBLock，菜单栏出现键盘图标。
3. 点图标 →「屏蔽内置键盘」：
   - 第一次会提示安装后台助手 → 输入一次管理员密码；
   - 如果提示需要「输入监控」授权，点「修复…」，按弹窗指引勾选 `kblock-helper`，再点「已勾选，继续」。
4. 再次点「屏蔽内置键盘」即可生效。

App 使用 ad-hoc 签名、未做公证。如果系统提示无法打开，右键 App →「打开」，或执行：

```bash
xattr -dr com.apple.quarantine /Applications/KBLock.app
```

### 从源码构建

需要 Xcode Command Line Tools（`xcode-select --install`），不需要完整 Xcode。

```bash
git clone https://github.com/zhouyining-stat/KBLock.git
cd KBLock
./build.sh
open build/KBLock.app
```

`build.sh` 只在 `Sources/helper.swift` 变化时才重编后台助手，并且不对它做 `--deep` 重签——这样升级 App 界面不会让「输入监控」授权失效。

**建议先准备一张签名证书**：如果钥匙串里有名为 `KBLock Dev Signing` 的代码签名身份，`build.sh` 会用它加固定标识 `com.local.kblock.helper` 给助手签名，这样重新编译助手也不会让「输入监控」授权失效。没有这张证书时助手退回 ad-hoc 签名，每次改助手都要重新授权一次。

## 使用

| 场景 | 操作 |
|---|---|
| 开始工作 | 点菜单栏图标 →「屏蔽内置键盘」 |
| 恢复 | 点同一位置 →「恢复内置键盘」 |
| 锁屏 / 睡眠 / 切换用户 | 自动恢复，无需干预 |
| 回来继续用 | 再点一次「屏蔽内置键盘」（解锁不会自动重新屏蔽） |
| 定时恢复 | 菜单 →「自动恢复」→ 5/10/15/30/60 分钟 |
| 无外接键盘时 | 菜单 →「无外接键盘时」→ 3/5/10/15/30 分钟（默认 5，到时自动恢复） |
| 卸载 | 按住 `⌥` 打开菜单 →「卸载后台助手」，再退出并删除 App |

### 安全机制

以下任一情况都会立即释放内置键盘：

- **锁屏** — 登录窗口必须能打字
- **睡眠 / 休眠** — 唤醒后可能要认证；同时避免跨睡眠的独占状态失效
- **切换用户** — 否则下一个用户在登录窗口用不了内置键盘
- **外接键盘断开连续 4 秒** — 仅当这次屏蔽期间接上过外接键盘时生效；助手侧检测，蓝牙瞬断有 2 个周期的缓冲
- **定时恢复到点**（默认关闭）
- **退出 KBLock / 卸载助手**

另外，**没有外接键盘也可以屏蔽**（1.1.0 起）：点「屏蔽内置键盘」时会弹一次说明后果的确认框，可勾「以后不再提示」（偏好键 skipNoExternalWarning），之后不再打扰。屏蔽后内置键盘完全无响应，**用鼠标或触控板点菜单栏图标即可恢复**；锁屏、睡眠、切换用户、定时恢复照样生效。

这种「一开始就没有外接键盘」的屏蔽不会因为外接键盘断开而自动恢复——否则刚屏蔽就会被自己解除。作为补偿，它**默认带 5 分钟兜底时限**：菜单 →「无外接键盘时」可设 3/5/10/15/30 分钟，并与「自动恢复」取较紧的一个。到点由 root 助手自己释放内置键盘，不依赖 App 或任何输入设备——所以即使鼠标 / 触控板同时失灵，也不会被永久锁死，最长等 5 分钟。

以下情况不需要处理，因此没有监控：

- **关机**：助手进程随系统退出，独占自然释放；重启后默认不屏蔽。
- **屏保 / 显示器休眠**：需要密码时必然触发真正的锁屏事件；不锁屏的屏保没有认证风险。

## 工作原理

```
┌────────────────────────┐        Unix socket         ┌──────────────────────────┐
│ KBLock.app（用户权限）  │  /var/run/kblock.sock      │ com.kblock.helper（root）│
│ 菜单栏 / 状态机 / 倒计时 │ ─────────────────────────▶ │ 独占 / 释放内置键盘       │
└────────────────────────┘   block / unblock / status └──────────────────────────┘
                                                         LaunchDaemon，开机自启
```

1. App 枚举键盘（只读 `IOHIDManagerCopyDevices`，不 open、不需要权限），区分内置与外接。
2. 点「屏蔽」时，助手新建一个只匹配 `Transport = FIFO/SPI` 的 manager，对内置键盘做**第一次** `IOHIDDeviceOpen(dev, kIOHIDOptionsTypeSeizeDevice)`。
3. 用 `IOHIDDeviceCreate` 造一个独立 client 试探打开：只有返回 `kIOReturnExclusiveAccess` 才算真的独占成功，否则自动退回 manager 级 seize；两种都不生效就明确报错，不会假报成功。
4. 释放时 `IOHIDDeviceClose` / `IOHIDManagerClose`，键盘立刻恢复。

助手只做这一件事，没有 UI、不存配置；App 崩溃不会影响已建立的独占，但锁屏/睡眠保护依赖 App 在运行。

## 故障排查

```bash
tail -f /var/log/kblock.log      # 助手日志（独占结果、错误码）
```

只读探测（不独占、不需要 root）：

```bash
/Applications/KBLock.app/Contents/Resources/kblock-helper --probe
```

常见错误码：

| 错误码 | 含义 | 处理 |
|---|---|---|
| `0xE00002E2` | `kIOReturnNotPermitted` | 没给「输入监控」权限，点「修复…」重新授权 |
| `0xE00002C5` | `kIOReturnExclusiveAccess` | 设备被别的程序独占（如 Karabiner），先退出它 |
| `0xE00002C1` | `kIOReturnNotPrivileged` | 助手不是以 root 运行，检查 LaunchDaemon |

> **升级 KBLock 后明明开着「输入监控」却报 `kIOReturnNotPermitted`**：授权是绑在助手这个二进制上的，而助手是 ad-hoc 签名，重新编译就换了 hash。系统设置里那条仍然显示为开，但对新二进制无效。在「隐私与安全性 → 输入监控」里选中 `kblock-helper` 按 **−** 删掉，再回 App 点「修复…」触发新的授权弹窗（没弹窗就用 **+** 手动添加）。App 的修复弹窗里有「复制助手路径」按钮可直接复制。

万一键盘没恢复，用触控板点菜单栏图标即可；命令行兜底：

```bash
sudo launchctl bootout system/com.kblock.helper   # 停掉助手，键盘立刻恢复
```

需要时再启动：

```bash
sudo launchctl bootstrap system /Library/LaunchDaemons/com.kblock.helper.plist
```

## 卸载

```bash
sudo /bin/sh "/Applications/KBLock.app/Contents/Resources/uninstall-helper.sh"
```

然后退出 App，删除 `/Applications/KBLock.app`。

## 项目结构

```
KBLock/
├── Sources/
│   ├── main.swift          菜单栏 App：状态机、菜单、系统事件监听
│   └── helper.swift        root 助手：枚举、独占、校验、socket
├── Resources/
│   ├── Info.plist
│   └── AppIcon.icns
├── Scripts/
│   ├── install-helper.sh   安装 LaunchDaemon（需 root）
│   ├── uninstall-helper.sh
│   └── make-icon.swift     生成图标（纯手绘，不依赖 SF Symbols）
├── build.sh
├── README.md               英文文档
└── README.zh-CN.md         中文文档
```

## 已知限制

- 本工具禁用的是**内置键盘**；外接键盘断开检测以"系统里是否还有键盘设备"为准。USB 接收器式键盘即使键盘本体关机，接收器仍会被识别为键盘。
- 如果 KBLock **崩溃**（不是正常退出），助手会继续保持独占，直到你重新打开 KBLock 或外接键盘断开。锁屏 / 睡眠保护依赖 App 在运行。
- 解锁 / 唤醒后不会自动重新屏蔽，需要手动点一次。
- 本地 socket 权限为 `0666`，本机同一用户下的其他进程也可以发送屏蔽 / 恢复指令。个人工具可以接受，多用户环境需自行收紧。
- App 未做公证，使用 ad-hoc 签名。

## License

[MIT](LICENSE)
