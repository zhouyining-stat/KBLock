# KBLock

<p align="center"><img src="docs/icon.png" width="128" alt="KBLock icon"></p>

**English** · [简体中文](README.zh-CN.md)

A tiny macOS menu bar utility that **temporarily disables the MacBook's built-in keyboard while Bluetooth / USB keyboards keep working**.

Built for the laptop-on-a-stand, external-monitor setup: the built-in keyboard stops reacting to accidental presses, while the trackpad, Touch ID and the power button keep working.

- One-click block / restore from the menu bar
- Only the **built-in keyboard** is disabled; Bluetooth and USB keyboards are untouched
- Restores automatically on screen lock, sleep, user switch and external keyboard disconnect, so you cannot lock yourself out
- Works even with **no external keyboard attached** (capped at 5 minutes by default, so it always ends on its own)
- Optional timer (5/10/15/30/60 minutes, off by default)
- No kernel extension, no CGEventTap, no swallowing of keyboard events

> How it works: a root background helper seizes the Apple built-in keyboard HID device with IOKit `kIOHIDOptionsTypeSeizeDevice`, so events are dropped at the HID layer. Seizing requires admin rights and the Input Monitoring permission (a TCC restriction that even root cannot bypass).

## Interface

The menu bar icon has three states and never shows text:

| Icon | Meaning |
|---|---|
| Outlined keyboard | Built-in keyboard is active |
| Filled keyboard | Built-in keyboard is blocked |
| Warning triangle | Needs a fix (helper missing / not responding / outdated / permission missing) |

Menu (the app's labels are currently Simplified Chinese; translated here):

```
Built-in keyboard blocked · 9:59 left
External keyboard: MX Keys Mini B
────────────────────────
Restore built-in keyboard     ⌘B
Auto-restore: Off             ▸
────────────────────────
Quit KBLock                   ⌘Q
```

- The countdown only appears in the menu; the menu bar itself never animates.
- "Uninstall helper…" only appears while holding `⌥` (Option) when opening the menu.

## Requirements

- macOS 11 or later (developed and tested on macOS 14 / Apple Silicon)
- Intel and Apple Silicon both supported
- One-time admin password to install the background helper
- Input Monitoring permission for `kblock-helper` before the first block

## Install

### From a release

1. Download the latest `KBLock-x.y.z.zip`, unzip it, and drag `KBLock.app` into Applications.
2. Launch KBLock; a keyboard icon appears in the menu bar.
3. Click the icon → "Block built-in keyboard":
   - The first time it offers to install the background helper → enter your admin password once;
   - If it asks for Input Monitoring, click "Fix…", tick `kblock-helper` as the dialog says, then click "Done, continue".
4. Click "Block built-in keyboard" again to take effect.

The app is ad-hoc signed and not notarized. If macOS refuses to open it, right-click the app → Open, or run:

```bash
xattr -dr com.apple.quarantine /Applications/KBLock.app
```

### From source

Xcode Command Line Tools are enough (`xcode-select --install`); full Xcode is not needed.

```bash
git clone https://github.com/zhouyining-stat/KBLock.git
cd KBLock
./build.sh
open build/KBLock.app
```

`build.sh` rebuilds the helper only when `Sources/helper.swift` changes, and never re-signs it with `--deep`, so upgrading the UI does not invalidate the Input Monitoring permission.

**Recommended:** if your keychain holds a code-signing identity named `KBLock Dev Signing`, `build.sh` signs the helper with it and a fixed identifier (`com.local.kblock.helper`), so the Input Monitoring grant survives helper rebuilds. Without that identity the helper is ad-hoc signed, and every helper change means re-authorizing in System Settings.

## Usage

| Task | How |
|---|---|
| Start working | Click the menu bar icon → "Block built-in keyboard" |
| Restore | Click the same item → "Restore built-in keyboard" |
| Screen lock / sleep / user switch | Restored automatically, nothing to do |
| Coming back | Click "Block built-in keyboard" again (unlocking does not re-block) |
| Timed restore | Menu → "Auto-restore" → 5/10/15/30/60 minutes |
| No external keyboard | Menu → "When no external keyboard" → 3/5/10/15/30 minutes (default 5, auto-restores) |
| Uninstall | Hold `⌥`, open the menu → "Uninstall helper…", then quit and delete the app |

### Safety nets

Any of the following releases the built-in keyboard immediately:

- **Screen lock** — the login window must be able to type
- **Sleep / hibernate** — you may need to authenticate on wake, and it avoids a stale seize across sleep
- **User switch** — otherwise the next user cannot type at the login window
- **External keyboard gone for 4 seconds** — only when an external keyboard was present during this block; checked by the helper, with two poll cycles of slack for Bluetooth drop-outs
- **Timer expiry** (off by default)
- **Quitting KBLock / uninstalling the helper**

Blocking without an external keyboard (1.1.0+): clicking "Block built-in keyboard" shows a one-time confirmation explaining the consequences — tick "Don't ask again" (preference key `skipNoExternalWarning`) to skip it later. Once blocked, the built-in keyboard is completely dead: **use the mouse or trackpad and the menu bar icon to restore**; screen lock, sleep, user switch and the timer still apply.

Such a block is deliberately *not* undone when an external keyboard disappears — otherwise it would release itself right after starting. Instead it is **capped at 5 minutes by default**: Menu → "When no external keyboard" offers 3/5/10/15/30 minutes, and the effective limit is the tighter of that and the auto-restore timer. The root helper releases the keyboard on its own when the deadline passes, with no dependency on the app or on any input device — so even if the mouse and trackpad both die, the worst case is a 5-minute wait.

Two cases need no handling, so they are not monitored:

- **Shutdown** — the helper exits with the system and the seize is released; nothing is blocked after a reboot.
- **Screen saver / display sleep** — a password-protected screen saver always triggers a real lock event; a screen saver without a password poses no authentication risk.

## How it works

```
┌──────────────────────────┐        Unix socket        ┌────────────────────────────┐
│ KBLock.app (user rights) │  /var/run/kblock.sock     │ com.kblock.helper (root)   │
│ menu bar / state / timer │ ────────────────────────▶ │ seize / release keyboard   │
└──────────────────────────┘  block / unblock / status └────────────────────────────┘
                                                            LaunchDaemon, starts at boot
```

1. The app enumerates keyboards (read-only `IOHIDManagerCopyDevices`, which opens nothing and needs no permission) and tells built-in from external.
2. On "block", the helper creates a manager matching only `Transport = FIFO/SPI` and performs the **first** `IOHIDDeviceOpen(dev, kIOHIDOptionsTypeSeizeDevice)` on the built-in keyboard.
3. It then tries an independent client created with `IOHIDDeviceCreate`: only `kIOReturnExclusiveAccess` proves the seize really took effect; otherwise it falls back to a manager-level seize. If neither works it reports an error instead of a false success.
4. On release, `IOHIDDeviceClose` / `IOHIDManagerClose` and the keyboard works again at once.

The helper does exactly this one job: no UI, no stored configuration. An app crash does not undo an established seize, but the lock / sleep protection does depend on the app running.

## Troubleshooting

```bash
tail -f /var/log/kblock.log      # helper log (seize result, error codes)
```

Read-only probe (no seize, no root):

```bash
/Applications/KBLock.app/Contents/Resources/kblock-helper --probe
```

Common error codes:

| Code | Meaning | Fix |
|---|---|---|
| `0xE00002E2` | `kIOReturnNotPermitted` | Input Monitoring not granted; click "Fix…" and authorize again |
| `0xE00002C5` | `kIOReturnExclusiveAccess` | Another process already seizes the device (e.g. Karabiner); quit it first |
| `0xE00002C1` | `kIOReturnNotPrivileged` | The helper is not running as root; check the LaunchDaemon |

> **After upgrading KBLock and seeing `kIOReturnNotPermitted` even though Input Monitoring is on:** the grant is bound to the helper binary, and the helper is ad-hoc signed, so a new build has a new hash. The old row in System Settings still looks enabled but no longer applies. Select `kblock-helper` in Privacy & Security → Input Monitoring and press `−` to remove it, then click "Fix…" in the app to trigger a fresh prompt (add it with `+` if no prompt appears). The app's fix dialog has a "Copy helper path" button for this.

If the keyboard ever fails to come back, click the menu bar icon with the trackpad. Command-line fallback:

```bash
sudo launchctl bootout system/com.kblock.helper   # stops the helper, the keyboard recovers at once
```

Start it again later:

```bash
sudo launchctl bootstrap system /Library/LaunchDaemons/com.kblock.helper.plist
```

## Uninstall

```bash
sudo /bin/sh "/Applications/KBLock.app/Contents/Resources/uninstall-helper.sh"
```

Then quit the app and delete `/Applications/KBLock.app`.

## Project layout

```
KBLock/
├── Sources/
│   ├── main.swift          menu bar app: state machine, menu, system events
│   └── helper.swift        root helper: enumeration, seize, verification, socket
├── Resources/
│   ├── Info.plist
│   └── AppIcon.icns
├── Scripts/
│   ├── install-helper.sh   installs the LaunchDaemon (needs root)
│   ├── uninstall-helper.sh
│   └── make-icon.swift     draws the icon (hand-drawn, no SF Symbols)
├── build.sh
├── README.md               English docs
└── README.zh-CN.md         Chinese docs
```

## Known limitations

- Only the **built-in keyboard** is disabled; external-keyboard detection means "is there any keyboard device left in the system". With a USB dongle keyboard, the dongle still counts as a keyboard even when the keyboard itself is switched off.
- If KBLock **crashes** (rather than quitting normally), the helper keeps the seize until you reopen KBLock or an external keyboard disappears. Lock / sleep protection depends on the app running.
- Unlock / wake do not re-block automatically; click once.
- The local socket is mode `0666`, so any other process of the same user can send block / unblock. Fine for a personal tool; tighten it in multi-user environments.
- The app is not notarized and uses ad-hoc signing.

## License

[MIT](LICENSE)