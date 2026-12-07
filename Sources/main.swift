// KBLock — 菜单栏小应用：屏蔽/恢复 Mac 内置键盘，蓝牙或外接键盘照常使用。
import AppKit
import CryptoKit
import Security
import IOKit
import IOKit.hid

let kbSocketPath = "/var/run/kblock.sock"
let autoKey = "autoMinutes"
let noExternalKey = "noExternalMinutes"
let noExternalDefaultMinutes = 5
let noExternalWarnKey = "skipNoExternalWarning"
let installedHelperPath = "/Library/PrivilegedHelperTools/com.kblock.helper"

// MARK: - 小工具

func shQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func fileHash(_ path: String) -> String? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// 代码签名哈希（cdhash）。用了固定签名身份后，重新签名只改变文件字节里的时间戳，
/// cdhash 不变 —— 所以判断助手是否过期必须比 cdhash，不能比文件 sha256。
func codeHash(_ path: String) -> String? {
    var staticCode: SecStaticCode?
    guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &staticCode) == errSecSuccess,
          let code = staticCode else { return nil }
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let dict = info as? [String: Any],
          let unique = dict[kSecCodeInfoUnique as String] as? Data else { return nil }
    return unique.map { String(format: "%02x", $0) }.joined()
}

/// 与后台助手通信，返回解析后的 JSON；助手没装/没起来时返回 nil。
func request(_ cmd: String, timeout: TimeInterval = 2) -> [String: Any]? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutablePointer(to: &addr.sun_path) { p in
        p.withMemoryRebound(to: CChar.self, capacity: 104) { c in
            _ = strlcpy(c, kbSocketPath, 104)
        }
    }
    let r = withUnsafePointer(to: &addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard r == 0 else { return nil }

    _ = cmd.withCString { write(fd, $0, strlen($0)) }
    var buf = [UInt8](repeating: 0, count: 4096)
    let n = read(fd, &buf, buf.count)
    guard n > 0, let s = String(bytes: buf[0..<n], encoding: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]
}

/// 只读枚举，不 open，不需要任何权限
func connectedKeyboards() -> [(name: String, builtIn: Bool)] {
    let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    let match: [String: Any] = [
        kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
        kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard,
    ]
    IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)
    let devices = (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>) ?? []
    return devices.map { d in
        let name = (IOHIDDeviceGetProperty(d, kIOHIDProductKey as CFString) as? String) ?? "未知键盘"
        var builtIn = false
        if let n = IOHIDDeviceGetProperty(d, kIOHIDBuiltInKey as CFString) as? NSNumber {
            builtIn = n.boolValue
        } else if let t = IOHIDDeviceGetProperty(d, kIOHIDTransportKey as CFString) as? String {
            builtIn = (t == "FIFO" || t == "SPI")
        }
        return (name, builtIn)
    }
}

// MARK: - 状态模型

enum Failure {
    case none
    case notPermitted
    case other(String)
}

enum Mode {
    case ready
    case blocked(remaining: Int)
    case needsFix(Fix)

    enum Fix {
        case install
        case restart
        case update
        case grantPermission
    }
}

// MARK: -

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!

    // 探针结果
    private var connected = false
    private var outdated = false
    private var blocked = false
    private var remaining = 0
    private var helperError: String?
    private var lastFailure: Failure = .none
    private var externalNames: [String] = []

    // 短暂提示
    private var noticeText: String?
    private var noticeUntil: Date?
    private var lastSeenHelperError: String?

    // 菜单项
    private var statusLine: NSMenuItem!
    private var deviceLine: NSMenuItem!
    private var noticeLine: NSMenuItem!
    private var actionItem: NSMenuItem!
    private var autoItem: NSMenuItem!
    private var autoSubmenu: NSMenu!
    private var noExternalItem: NSMenuItem!
    private var noExternalSubmenu: NSMenu!
    private var uninstallItem: NSMenuItem!

    private var timer: Timer?

    private var autoMinutes: Int = {
        let d = UserDefaults.standard
        if d.object(forKey: autoKey) == nil { return 0 }   // 默认不自动恢复
        return d.integer(forKey: autoKey)
    }()

    /// 没有外接键盘时的兜底时限（分钟，默认 5）。让这种屏蔽一定是"临时"的：
    /// 即使鼠标/触控板也失灵，到点助手也会自己释放内置键盘。
    private var noExternalMinutes: Int = {
        let d = UserDefaults.standard
        if d.object(forKey: noExternalKey) == nil { return noExternalDefaultMinutes }
        return d.integer(forKey: noExternalKey)
    }()

    private lazy var bundleHelperHash: String? = {
        guard let path = Bundle.main.path(forResource: "kblock-helper", ofType: nil) else { return nil }
        return codeHash(path)
    }()

    private var helperInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: installedHelperPath)
    }

    private let autoChoices: [(String, Int)] = [
        ("5 分钟", 5), ("10 分钟", 10), ("15 分钟", 15),
        ("30 分钟", 30), ("60 分钟", 60), ("关闭", 0),
    ]

    private let noExternalChoices: [(String, Int)] = [
        ("3 分钟", 3), ("5 分钟", 5), ("10 分钟", 10),
        ("15 分钟", 15), ("30 分钟", 30),
    ]

    // MARK: 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.imagePosition = .imageLeading
        statusItem.button?.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)

        buildMenu()
        observeSystemEvents()

        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        refreshKeyboards()
        refresh()
    }

    /// 有倒计时时每秒刷新；空闲时每 5 秒一次（菜单打开会立即刷新）
    private var tickCounter = 0

    private func tick() {
        tickCounter += 1
        if (blocked && remaining > 0) || tickCounter % 5 == 0 {
            refresh()
        } else if let until = noticeUntil, Date() > until {
            noticeText = nil
            noticeUntil = nil
            render()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 退出时务必释放，避免助手继续独占
        if blocked {
            _ = request("unblock")
        }
    }

    // MARK: 系统事件 → 自动恢复

    private func observeSystemEvents() {
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            self?.restore(reason: "锁屏")
        }
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
        }

        let wc = NSWorkspace.shared.notificationCenter
        wc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.restore(reason: "睡眠")
        }
        wc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.restore(reason: "切换用户")
        }
        wc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
        }
    }

    /// 锁屏 / 睡眠 / 休眠 / 关机 / 切换用户 / 屏保 → 释放内置键盘
    private func restore(reason: String) {
        guard connected, blocked else { return }
        _ = request("unblock")
        blocked = false
        showNotice("\(reason)时已自动恢复内置键盘")
        refresh()
    }

    // MARK: 状态推导（唯一入口）

    private func currentMode() -> Mode {
        if !connected {
            return .needsFix(helperInstalled ? .restart : .install)
        }
        if outdated {
            return .needsFix(.update)
        }
        if case .notPermitted = lastFailure {
            return .needsFix(.grantPermission)
        }
        if blocked {
            return .blocked(remaining: remaining)
        }
        return .ready
    }

    // MARK: 刷新

    private func refresh() {
        let resp = request("status")
        let wasBlocked = blocked
        connected = resp != nil
        blocked = (resp?["blocked"] as? Bool) ?? false
        remaining = (resp?["remaining"] as? Int) ?? 0
        helperError = resp?["error"] as? String

        // 助手报「缺输入监控」时直接切到修复态，省得先点一次屏蔽才知道
        let errCode = (resp?["code"] as? Int) ?? 0
        if errCode == -536870174 {
            lastFailure = .notPermitted
        } else if case .notPermitted = lastFailure {
            lastFailure = .none
        }

        let installedHash = installedHelperHash()
        outdated = connected && installedHash != nil && bundleHelperHash != nil && installedHash != bundleHelperHash

        // 刚从"已屏蔽"变回"未屏蔽"：立刻清掉「已屏蔽…」的临时提示，
        // 否则解除后菜单里还会挂着那条 20 秒的提示，看起来像没解除
        if wasBlocked && !blocked {
            noticeText = nil
            noticeUntil = nil
        }

        // 助手侧的错误只在新出现时提示一次（例如自动恢复了，说明原因）
        if let e = helperError, !e.isEmpty, e != lastSeenHelperError {
            lastSeenHelperError = e
            showNotice(e)
        } else if helperError == nil || helperError?.isEmpty == true {
            lastSeenHelperError = nil
        }

        if let until = noticeUntil, Date() > until {
            noticeText = nil
            noticeUntil = nil
        }

        render()
    }

    private func showNotice(_ text: String) {
        noticeText = text
        noticeUntil = Date().addingTimeInterval(20)
    }

    /// 只在菜单打开时枚举外接键盘（状态栏用不到设备名）
    private func refreshKeyboards() {
        externalNames = connectedKeyboards().filter { !$0.builtIn }.map(\.name)
    }

    // 已安装助手的 SHA256 按 mtime+size 缓存，避免每秒重算
    private var cachedHelperHash: String?
    private var cachedHelperStamp: String?

    private func installedHelperHash() -> String? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: installedHelperPath)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        let stamp = "\(mtime)-\(size)"
        if stamp == cachedHelperStamp { return cachedHelperHash }
        let hash = codeHash(installedHelperPath)
        cachedHelperStamp = stamp
        cachedHelperHash = hash
        return hash
    }

    // MARK: 渲染

    private func render() {
        let mode = currentMode()

        // 状态行
        switch mode {
        case .ready:
            statusLine.title = "内置键盘正常"
        case .blocked(let r):
            statusLine.title = r > 0
                ? "内置键盘已屏蔽 · 剩余 \(clock(r))"
                : "内置键盘已屏蔽 · 手动恢复"
        case .needsFix(let fix):
            switch fix {
            case .install: statusLine.title = "未安装后台助手"
            case .restart: statusLine.title = "后台助手未响应"
            case .update: statusLine.title = "后台助手需要更新"
            case .grantPermission: statusLine.title = "需要「输入监控」授权"
            }
        }

        // 外接键盘
        if externalNames.isEmpty {
            deviceLine.title = blocked
                ? "外接键盘：未检测到"
                : "外接键盘：未检测到（屏蔽限时 \(noExternalMinutes) 分钟，可用鼠标恢复）"
        } else if externalNames.count == 1 {
            deviceLine.title = "外接键盘：\(externalNames[0])"
        } else {
            deviceLine.title = "外接键盘：\(externalNames.count) 个 · \(externalNames.joined(separator: "、"))"
        }

        // 短暂提示
        if let text = noticeText {
            noticeLine.title = "⚠︎ " + text
            noticeLine.isHidden = false
        } else {
            noticeLine.isHidden = true
        }

        // 主按钮
        switch mode {
        case .ready: actionItem.title = "屏蔽内置键盘"
        case .blocked: actionItem.title = "恢复内置键盘"
        case .needsFix: actionItem.title = "修复…"
        }

        // 状态栏图标：空心=正常，实心=已屏蔽，警告=需要修复；不显示任何文字
        let symbol: String
        switch mode {
        case .ready: symbol = "keyboard"
        case .blocked: symbol = "keyboard.fill"
        case .needsFix: symbol = "exclamationmark.triangle.fill"
        }
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "KBLock") {
            image.isTemplate = true
            statusItem.button?.image = image
        }
        statusItem.button?.title = ""

        switch mode {
        case .blocked(let r):
            statusItem.button?.toolTip = r > 0
                ? "KBLock：内置键盘已屏蔽，剩余 \(clock(r))"
                : "KBLock：内置键盘已屏蔽"
        case .ready:
            statusItem.button?.toolTip = "KBLock：内置键盘正常"
        case .needsFix(let fix):
            switch fix {
            case .install: statusItem.button?.toolTip = "KBLock：后台助手未安装"
            case .restart: statusItem.button?.toolTip = "KBLock：后台助手未响应"
            case .update: statusItem.button?.toolTip = "KBLock：后台助手需要更新"
            case .grantPermission: statusItem.button?.toolTip = "KBLock：需要「输入监控」权限"
            }
        }
    }

    private func clock(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    // MARK: 菜单

    private func buildMenu() {
        let menu = NSMenu()
        menu.delegate = self

        statusLine = NSMenuItem(title: "状态：—", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)

        deviceLine = NSMenuItem(title: "外接键盘：—", action: nil, keyEquivalent: "")
        deviceLine.isEnabled = false
        menu.addItem(deviceLine)

        noticeLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        noticeLine.isEnabled = false
        noticeLine.isHidden = true
        menu.addItem(noticeLine)

        menu.addItem(.separator())

        actionItem = NSMenuItem(title: "屏蔽内置键盘", action: #selector(actionTapped), keyEquivalent: "b")
        actionItem.target = self
        menu.addItem(actionItem)

        autoItem = NSMenuItem(title: "自动恢复：关闭", action: nil, keyEquivalent: "")
        autoSubmenu = NSMenu()
        for (title, minutes) in autoChoices {
            let item = NSMenuItem(title: title, action: #selector(chooseAuto(_:)), keyEquivalent: "")
            item.target = self
            item.tag = minutes
            autoSubmenu.addItem(item)
        }
        autoItem.submenu = autoSubmenu
        menu.addItem(autoItem)

        noExternalItem = NSMenuItem(title: "无外接键盘时：5 分钟", action: nil, keyEquivalent: "")
        noExternalSubmenu = NSMenu()
        for (title, minutes) in noExternalChoices {
            let item = NSMenuItem(title: title, action: #selector(chooseNoExternal(_:)), keyEquivalent: "")
            item.target = self
            item.tag = minutes
            noExternalSubmenu.addItem(item)
        }
        noExternalItem.submenu = noExternalSubmenu
        menu.addItem(noExternalItem)

        menu.addItem(.separator())

        // 按住 ⌥ 才显示
        uninstallItem = NSMenuItem(title: "卸载后台助手…", action: #selector(uninstallTapped), keyEquivalent: "")
        uninstallItem.target = self
        uninstallItem.isHidden = true
        menu.addItem(uninstallItem)

        let quit = NSMenuItem(title: "退出 KBLock", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
        updateAutoCheckmarks()
        updateNoExternalCheckmarks()
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshKeyboards()
        refresh()
        uninstallItem.isHidden = !NSEvent.modifierFlags.contains(.option)
    }

    private func updateAutoCheckmarks() {
        for item in autoSubmenu.items {
            item.state = (item.tag == autoMinutes) ? .on : .off
        }
        autoItem.title = autoMinutes == 0 ? "自动恢复：关闭" : "自动恢复：\(autoMinutes) 分钟"
    }

    private func updateNoExternalCheckmarks() {
        for item in noExternalSubmenu.items {
            item.state = (item.tag == noExternalMinutes) ? .on : .off
        }
        noExternalItem.title = "无外接键盘时：\(noExternalMinutes) 分钟"
    }

    // MARK: 主按钮

    @objc private func actionTapped() {
        refresh()   // 点击时重新取状态，避免使用陈旧快照
        switch currentMode() {
        case .blocked:
            _ = request("unblock")
            lastFailure = .none
            refresh()
        case .ready:
            blockNow()
        case .needsFix(let fix):
            apply(fix)
        }
    }

    private func blockNow() {
        // 没有外接键盘也允许屏蔽，但一定带兜底时限，保证这次屏蔽是"临时"的
        let hasExternal = hasExternalKeyboard()
        if !hasExternal,
           !UserDefaults.standard.bool(forKey: noExternalWarnKey),
           !confirmBlockWithoutExternal() {
            return
        }

        let plan = effectiveBlock()
        guard let resp = request(plan.command) else {
            lastFailure = .other("后台助手没有响应")
            showNotice("后台助手没有响应")
            refresh()
            return
        }
        if (resp["ok"] as? Bool) == false {
            let code = (resp["code"] as? Int) ?? 0
            if code == -536870174 {
                lastFailure = .notPermitted
            } else {
                let msg = (resp["error"] as? String) ?? "未知错误"
                lastFailure = .other(msg)
                showNotice(msg)
            }
        } else {
            lastFailure = .none
            if !hasExternal {
                showNotice(plan.ttl > 0
                    ? "已屏蔽内置键盘：\(plan.ttl / 60) 分钟后自动恢复，也可用鼠标点菜单立即恢复"
                    : "已屏蔽内置键盘：用鼠标或触控板点菜单恢复")
            }
        }
        refresh()
    }

    /// 无外接键盘时的确认框：纯鼠标操作，不需要敲键盘
    private func confirmBlockWithoutExternal() -> Bool {
        let a = NSAlert()
        a.messageText = "没有检测到外接键盘"
        a.informativeText = """
        屏蔽后内置键盘完全无响应，只能用鼠标或触控板点菜单栏的 KBLock 图标恢复。
        本次最多 \(noExternalMinutes) 分钟后自动恢复；锁屏、睡眠、合盖、切换用户时也会恢复。
        """
        a.addButton(withTitle: "继续屏蔽")
        a.addButton(withTitle: "取消")
        a.showsSuppressionButton = true
        a.suppressionButton?.title = "以后不再提示"
        NSApp.activate(ignoringOtherApps: true)
        let ok = a.runModal() == .alertFirstButtonReturn
        if ok, a.suppressionButton?.state == .on {
            UserDefaults.standard.set(true, forKey: noExternalWarnKey)
        }
        return ok
    }

    private func hasExternalKeyboard() -> Bool {
        !connectedKeyboards().filter { !$0.builtIn }.isEmpty
    }

    /// 下发给助手的 block 命令。没有外接键盘时一定带时限：与「自动恢复」取较紧的一个。
    /// 即使鼠标 / 触控板也失灵，最多等到时限，助手就会自己释放内置键盘。
    private func effectiveBlock() -> (command: String, ttl: Int) {
        var ttl = autoMinutes * 60
        if !hasExternalKeyboard() {
            let cap = noExternalMinutes * 60
            ttl = ttl == 0 ? cap : min(ttl, cap)
        }
        return (ttl > 0 ? "block \(ttl)" : "block", ttl)
    }

    // MARK: 修复

    private func apply(_ fix: Mode.Fix) {
        let wasBlocked = blocked

        switch fix {
        case .install, .update:
            guard installHelper() else { refresh(); return }
        case .restart:
            guard runAdmin("/bin/launchctl kickstart -k system/com.kblock.helper") else { refresh(); return }
            Thread.sleep(forTimeInterval: 0.8)
        case .grantPermission:
            grantFlow(wasBlocked: wasBlocked)
            return
        }

        lastFailure = .none
        refresh()
        restoreBlockIfNeeded(wasBlocked)
        refresh()
    }

    private func restoreBlockIfNeeded(_ wasBlocked: Bool) {
        guard wasBlocked else { return }
        _ = request(effectiveBlock().command)
    }

    /// 打开输入监控设置 → 用户勾选 → 确认后重启助手
    private func grantFlow(wasBlocked: Bool) {
        if helperInstalled {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: installedHelperPath)
            p.arguments = ["--request-permission"]
            try? p.run()
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }

        let a = NSAlert()
        a.messageText = "在「输入监控」里勾选 kblock-helper"
        a.informativeText = """
        1. 系统设置 → 隐私与安全性 → 输入监控
        2. 打开 kblock-helper 的开关
           （列表里没有就点 +，按 Cmd+Shift+G 粘贴路径：
            /Library/PrivilegedHelperTools/com.kblock.helper）
        3. 如果列表里有 kblock-helper 却一直不生效，
           那条是旧版本的记录：选中按 − 删掉，再按第 2 步重新添加
        4. 勾好后回来点「已勾选，继续」
        """
        a.addButton(withTitle: "已勾选，继续")
        a.addButton(withTitle: "复制助手路径")
        a.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)

        // 「复制助手路径」不关闭窗口，方便直接 Cmd+Shift+G 粘贴
        var proceed = false
        while true {
            let r = a.runModal()
            if r == .alertSecondButtonReturn {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(installedHelperPath, forType: .string)
                continue
            }
            proceed = (r == .alertFirstButtonReturn)
            break
        }
        guard proceed else { return }

        if runAdmin("/bin/launchctl kickstart -k system/com.kblock.helper") {
            Thread.sleep(forTimeInterval: 0.8)
            lastFailure = .none
        }
        refresh()
        restoreBlockIfNeeded(wasBlocked)
        refresh()
    }

    private func installHelper() -> Bool {
        guard let helper = Bundle.main.path(forResource: "kblock-helper", ofType: nil),
              let script = Bundle.main.path(forResource: "install-helper", ofType: "sh") else {
            showNotice("应用包内缺少助手文件")
            return false
        }
        guard runAdmin("/bin/sh " + shQuote(script) + " " + shQuote(helper)) else {
            return false
        }
        for _ in 0..<20 {
            if request("ping") != nil { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        showNotice("助手已安装但没有响应，请查看 /var/log/kblock.log")
        return false
    }

    private func runAdmin(_ shellCommand: String) -> Bool {
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escaped)\" with administrator privileges"
        var errorInfo: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&errorInfo)
        if let errorInfo = errorInfo {
            let msg = (errorInfo[NSAppleScript.errorMessage] as? String) ?? "\(errorInfo)"
            if !msg.contains("User canceled") && !msg.contains("取消") {
                showNotice(msg)
            }
            return false
        }
        return true
    }

    // MARK: 其它动作

    @objc private func chooseAuto(_ sender: NSMenuItem) {
        autoMinutes = sender.tag
        UserDefaults.standard.set(autoMinutes, forKey: autoKey)
        updateAutoCheckmarks()
        refresh()
    }

    @objc private func chooseNoExternal(_ sender: NSMenuItem) {
        noExternalMinutes = sender.tag
        UserDefaults.standard.set(noExternalMinutes, forKey: noExternalKey)
        updateNoExternalCheckmarks()
        refresh()
    }

    @objc private func uninstallTapped() {
        let a = NSAlert()
        a.messageText = "卸载后台助手？"
        a.informativeText = "卸载后无法再屏蔽内置键盘，KBLock 本身保留。"
        a.addButton(withTitle: "卸载")
        a.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }

        if let script = Bundle.main.path(forResource: "uninstall-helper", ofType: "sh") {
            _ = runAdmin("/bin/sh " + shQuote(script))
        }
        refresh()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
