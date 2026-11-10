// 生成 KBLock 的 AppIcon.icns
// 纯手绘（不依赖 SF Symbols，便于开源分发）
import AppKit

let S: CGFloat = 1024
let canvas = NSRect(x: 0, y: 0, width: S, height: S)

let image = NSImage(size: canvas.size)
image.lockFocus()

// 背景：macOS 图标网格（824×824，圆角 185）
let bg = canvas.insetBy(dx: 100, dy: 100)
let bgPath = NSBezierPath(roundedRect: bg, xRadius: 185, yRadius: 185)
let gradient = NSGradient(colors: [
    NSColor(calibratedRed: 0.24, green: 0.29, blue: 0.38, alpha: 1),
    NSColor(calibratedRed: 0.10, green: 0.12, blue: 0.17, alpha: 1),
])
gradient?.draw(in: bgPath, angle: -90)

// 顶部高光
let highlight = NSBezierPath(roundedRect: bg.insetBy(dx: 6, dy: 6), xRadius: 179, yRadius: 179)
NSColor(calibratedWhite: 1, alpha: 0.08).setStroke()
highlight.lineWidth = 3
highlight.stroke()

// 键盘机身
let bodyRect = NSRect(x: 232, y: 362, width: 560, height: 300)
let body = NSBezierPath(roundedRect: bodyRect, xRadius: 44, yRadius: 44)
NSColor.white.setFill()
body.fill()

// 键帽
let keyColor = NSColor(calibratedRed: 0.18, green: 0.21, blue: 0.26, alpha: 1)
keyColor.setFill()

func key(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat) {
    NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: 44),
                 xRadius: 10, yRadius: 10).fill()
}

let rowX: CGFloat = 315
let gap: CGFloat = 26
for i in 0..<6 {
    let x = rowX + CGFloat(i) * (44 + gap)
    key(x, 570, 44)   // 第一排
    key(x, 500, 44)   // 第二排
}

// 第三排：左键 + 空格 + 右键
key(315, 430, 44)
key(315 + 44 + gap, 430, 254)
key(315 + 44 + gap + 254 + gap, 430, 44)

image.unlockFocus()

guard let tiff = image.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else {
    FileHandle.standardError.write("render failed\n".data(using: .utf8)!)
    exit(1)
}

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"
try! png.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
