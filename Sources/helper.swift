// kblock-helper — 以 root 身份运行的小后台，负责独占内置键盘。
// 用法： sudo kblock-helper            （作为 LaunchDaemon 常驻）
//       kblock-helper --probe         （只读探测，不独占，不需要 root）
//       kblock-helper --request-permission （普通用户运行，触发 TCC 授权弹窗）
import Foundation
import IOKit
import IOKit.hid

let socketPath = "/var/run/kblock.sock"

func logLine(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let line = "[\(f.string(from: Date()))] \(s)\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
}

func jsonString(_ o: [String: Any]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: o, options: [])
    return String(data: data, encoding: .utf8)!
}

func isBuiltInKeyboard(_ d: IOHIDDevice) -> Bool {
    if let v = IOHIDDeviceGetProperty(d, kIOHIDBuiltInKey as CFString) {
        if let n = v as? NSNumber { return n.boolValue }
        if let b = v as? Bool { return b }
    }
    if let t = IOHIDDeviceGetProperty(d, kIOHIDTransportKey as CFString) as? String,
       t == "FIFO" || t == "SPI" {
        return true
    }
    return false
}

func deviceName(_ d: IOHIDDevice) -> String {
    (IOHIDDeviceGetProperty(d, kIOHIDProductKey as CFString) as? String) ?? "?"
}

/// 匹配所有键盘（只用来枚举，不要 open）
func allKeyboardsManager() -> IOHIDManager {
    let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    let match: [String: Any] = [
        kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
        kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard,
    ]
    IOHIDManagerSetDeviceMatching(m, match as CFDictionary)
    return m
}

/// 只匹配内置键盘：内置键盘的 Transport 是 FIFO（Intel）或 SPI（Apple Silicon）。
/// 注意：IOHIDManager 的设备匹配会忽略 "Built-In" 键，所以这里用 Transport。
func builtInKeyboardManager() -> IOHIDManager {
    let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    let base: [String: Any] = [
        kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
        kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard,
    ]
    let matches: [[String: Any]] = ["FIFO", "SPI"].map { transport in
        var d = base
        d[kIOHIDTransportKey] = transport
        return d
    }
    IOHIDManagerSetDeviceMatchingMultiple(m, matches as CFArray)
    return m
}

func devices(of manager: IOHIDManager) -> [IOHIDDevice] {
    (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>).map(Array.init) ?? []
}

/// 用一个新的 IOHIDDevice（独立 client）试探：如果真被独占，会返回 kIOReturnExclusiveAccess
func isReallySeized(_ d: IOHIDDevice) -> Bool {
    let service = IOHIDDeviceGetService(d)
    guard service != 0, let probe = IOHIDDeviceCreate(kCFAllocatorDefault, service) else {
        return false
    }
    let r = IOHIDDeviceOpen(probe, IOOptionBits(kIOHIDOptionsTypeNone))
    if r == kIOReturnSuccess {
        IOHIDDeviceClose(probe, IOOptionBits(kIOHIDOptionsTypeNone))
        return false
    }
    return r == kIOReturnExclusiveAccess
}

// MARK: - 探测模式（不独占任何设备）

func probe() {
    let m = allKeyboardsManager()
    let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
    print("IOHIDManagerOpen: \(r)  (0 = ok, 非 0 通常是缺少输入监控权限)")
    let list = devices(of: m)
    print("键盘设备数: \(list.count)")
    for d in list {
        let transport = (IOHIDDeviceGetProperty(d, kIOHIDTransportKey as CFString) as? String) ?? "?"
        print("- \(deviceName(d))  [\(transport)]  builtIn=\(isBuiltInKeyboard(d))")
    }
    print("内置键盘匹配集: " + devices(of: builtInKeyboardManager()).map { deviceName($0) }.joined(separator: ", "))
    exit(0)
}

// MARK: - 常驻守护

final class Daemon {
    private var seizeMode: String?          // "device" | "manager"
    private var seizeManager: IOHIDManager?
    private var seizedDevices: [IOHIDDevice] = []
    private var deadline: Date?
    private var lastError: String?
    private var lastErrorCode: Int32 = 0
    private var permissionOK = true
    private var internalCount = 0
    private var externalCount = 0
    private var missingExternalTicks = 0
    /// 这次屏蔽开始时是否检测到过外接键盘（决定断开后要不要自动恢复）
    private var externalSeenDuringBlock = false

    func start() {
        startSocketServer { [weak self] cmd in
            guard let self = self else { return jsonString(["ok": false]) }
            return DispatchQueue.main.sync { self.handle(cmd) }
        }
        Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        refresh()
        logLine("helper started")
    }

    private func refresh() {
        var builtIns = 0
        var externals = 0
        for d in devices(of: allKeyboardsManager()) {
            if isBuiltInKeyboard(d) { builtIns += 1 } else { externals += 1 }
        }
        internalCount = builtIns
        externalCount = externals
    }

    private func status(ok: Bool = true) -> String {
        var d: [String: Any] = [
            "ok": ok,
            "blocked": !seizedDevices.isEmpty,
            "internals": internalCount,
            "externals": externalCount,
            "permission": permissionOK,
            "mode": seizeMode ?? "",
        ]
        if let dl = deadline {
            d["remaining"] = max(0, Int(dl.timeIntervalSinceNow))
        } else {
            d["remaining"] = seizedDevices.isEmpty ? 0 : -1
        }
        if let e = lastError { d["error"] = e }
        d["code"] = Int(lastErrorCode)
        return jsonString(d)
    }

    /// 方式一：对每个内置键盘设备直接 IOHIDDeviceOpen(seize)
    private func tryDeviceSeize() -> (Bool, String) {
        let manager = builtInKeyboardManager()
        let targets = devices(of: manager)
        guard !targets.isEmpty else { return (false, "没有匹配到内置键盘（Transport FIFO/SPI）") }
        guard !targets.contains(where: { !isBuiltInKeyboard($0) }) else {
            return (false, "匹配结果里混入了外接键盘，已中止")
        }

        var opened: [IOHIDDevice] = []
        for d in targets {
            let r = IOHIDDeviceOpen(d, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
            guard r == kIOReturnSuccess else {
                for o in opened { IOHIDDeviceClose(o, IOOptionBits(kIOHIDOptionsTypeNone)) }
                lastErrorCode = r
                if r == kIOReturnNotPermitted {
                    permissionOK = false
                    return (false, "缺少「输入监控」权限（kIOReturnNotPermitted）")
                }
                return (false, String(format: "设备级独占失败: 0x%08X", UInt32(bitPattern: r)))
            }
            opened.append(d)
        }

        let verified = targets.allSatisfy { isReallySeized($0) }
        guard verified else {
            for o in opened { IOHIDDeviceClose(o, IOOptionBits(kIOHIDOptionsTypeNone)) }
            logLine("device seize reported success but not effective")
            return (false, "设备级独占请求成功但未生效")
        }

        seizeManager = manager
        seizedDevices = opened
        seizeMode = "device"
        return (true, "")
    }

    /// 方式二：对整个 IOHIDManager 做 seize
    private func tryManagerSeize() -> (Bool, String) {
        let manager = builtInKeyboardManager()
        let targets = devices(of: manager)
        guard !targets.isEmpty else { return (false, "没有匹配到内置键盘（Transport FIFO/SPI）") }
        guard !targets.contains(where: { !isBuiltInKeyboard($0) }) else {
            return (false, "匹配结果里混入了外接键盘，已中止")
        }

        let r = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        guard r == kIOReturnSuccess else {
            lastErrorCode = r
            if r == kIOReturnNotPermitted {
                permissionOK = false
                return (false, "缺少「输入监控」权限（kIOReturnNotPermitted）")
            }
            return (false, String(format: "Manager 级独占失败: 0x%08X", UInt32(bitPattern: r)))
        }

        CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.05, true)
        var list = devices(of: manager)
        if list.isEmpty { list = targets }
        let verified = list.allSatisfy { isReallySeized($0) }
        guard verified else {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            logLine("manager seize reported success but not effective")
            return (false, "Manager 级独占请求成功但未生效")
        }

        seizeManager = manager
        seizedDevices = list
        seizeMode = "manager"
        return (true, "")
    }

    private func block(ttl: Int) -> String {
        refresh()
        if !seizedDevices.isEmpty { return status(ok: true) }
        guard internalCount > 0 else {
            lastError = "没有找到内置键盘"
            lastErrorCode = 0
            return status(ok: false)
        }
        // 允许没有外接键盘时屏蔽：这种情况下只能靠鼠标/触控板点菜单栏图标恢复，
        // 或由锁屏、睡眠、切换用户触发自动恢复。

        var errors: [String] = []
        let byDevice = tryDeviceSeize()
        if byDevice.0 {
            return finishBlock(ttl: ttl)
        }
        errors.append(byDevice.1)
        if lastErrorCode == kIOReturnNotPermitted {
            lastError = errors.joined(separator: "；")
            return status(ok: false)
        }

        let byManager = tryManagerSeize()
        if byManager.0 {
            return finishBlock(ttl: ttl)
        }
        errors.append(byManager.1)

        lastError = errors.joined(separator: "；")
        logLine("block failed: \(lastError!)")
        return status(ok: false)
    }

    private func finishBlock(ttl: Int) -> String {
        lastError = nil
        lastErrorCode = 0
        permissionOK = true
        externalSeenDuringBlock = externalCount > 0
        missingExternalTicks = 0
        deadline = ttl > 0 ? Date().addingTimeInterval(TimeInterval(ttl)) : nil
        logLine("blocked via \(seizeMode ?? "?") (\(seizedDevices.count) device(s)), ttl=\(ttl)s")
        return status(ok: true)
    }

    private func unblock() {
        if !seizedDevices.isEmpty {
            if seizeMode == "device" {
                for d in seizedDevices {
                    IOHIDDeviceClose(d, IOOptionBits(kIOHIDOptionsTypeNone))
                }
            }
            logLine("unblocked")
        }
        if let m = seizeManager {
            IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        seizedDevices = []
        seizeManager = nil
        seizeMode = nil
        deadline = nil
        externalSeenDuringBlock = false
        missingExternalTicks = 0
        refresh()
    }

    private func tick() {
        refresh()
        guard !seizedDevices.isEmpty else {
            missingExternalTicks = 0
            return
        }
        if externalCount > 0 {
            externalSeenDuringBlock = true
            missingExternalTicks = 0
        } else if externalSeenDuringBlock {
            // 屏蔽期间接上过外接键盘：它断开后连续两个周期都没再出现才恢复，避免蓝牙瞬断误触发
            missingExternalTicks += 1
            if missingExternalTicks >= 2 {
                lastError = "外接键盘已断开，自动恢复内置键盘"
                unblock()
            }
            return
        }
        // 一开始就没有外接键盘的屏蔽：不做"外接断开即恢复"，否则刚屏蔽就会被自己解除
        if let dl = deadline, Date() >= dl {
            lastError = "已到自动恢复时间"
            unblock()
        }
    }

    private func handle(_ cmd: String) -> String {
        let parts = cmd.split(separator: " ").map(String.init)
        guard let op = parts.first else { return jsonString(["ok": false, "error": "empty"]) }
        switch op {
        case "ping", "status":
            refresh()
            return status(ok: true)
        case "block":
            let ttl = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
            return block(ttl: ttl)
        case "unblock":
            unblock()
            return status(ok: true)
        default:
            return jsonString(["ok": false, "error": "unknown command"])
        }
    }
}

// MARK: - Unix socket 服务

func startSocketServer(_ handler: @escaping (String) -> String) {
    DispatchQueue.global().async {
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { logLine("socket() failed"); exit(2) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { p in
            p.withMemoryRebound(to: CChar.self, capacity: 104) { c in
                _ = strlcpy(c, socketPath, 104)
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let br = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        guard br == 0 else { logLine("bind failed: \(errno)"); exit(2) }
        chmod(socketPath, 0o666)
        guard listen(fd, 8) == 0 else { logLine("listen failed: \(errno)"); exit(2) }
        logLine("listening on \(socketPath)")

        while true {
            let client = accept(fd, nil, nil)
            if client < 0 { continue }
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var buf = [UInt8](repeating: 0, count: 512)
            let n = read(client, &buf, buf.count)
            var resp = jsonString(["ok": false, "error": "bad request"])
            if n > 0, let s = String(bytes: buf[0..<n], encoding: .utf8) {
                let cmd = s.trimmingCharacters(in: .whitespacesAndNewlines)
                resp = handler(cmd)
            }
            let line = resp + "\n"
            _ = line.withCString { write(client, $0, strlen($0)) }
            close(client)
        }
    }
}

// MARK: - main

// 以普通用户运行：触发 TCC「输入监控」授权弹窗，让助手出现在系统设置的列表里
if CommandLine.arguments.contains("--request-permission") {
    let m = allKeyboardsManager()
    let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
    print("request-permission result: \(r)")
    Thread.sleep(forTimeInterval: 8)
    exit(0)
}

if CommandLine.arguments.contains("--probe") {
    probe()
}

if geteuid() != 0 {
    FileHandle.standardError.write("kblock-helper must run as root\n".data(using: .utf8)!)
    exit(2)
}

signal(SIGPIPE, SIG_IGN)
let daemon = Daemon()
daemon.start()
CFRunLoopRun()
