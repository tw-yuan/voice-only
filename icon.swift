// 產生 App 圖示：橘色是被去掉的喇叭聲，白色是留下的人聲。用法：swift icon.swift <輸出的 .iconset 資料夾>
import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
let bars: [(mic: CGFloat, voice: CGFloat)] = [(0.30, 0.05), (0.52, 0.22), (0.74, 0.58), (0.60, 0.42), (0.80, 0.30), (0.46, 0.12), (0.28, 0.05)]

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let size = CGFloat(points * scale)
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
        let plate = NSRect(x: 0, y: 0, width: size, height: size).insetBy(dx: size * 0.1, dy: size * 0.1)
        NSColor(red: 0.114, green: 0.071, blue: 0.086, alpha: 1).setFill()
        NSBezierPath(roundedRect: plate, xRadius: size * 0.18, yRadius: size * 0.18).fill()
        let step = plate.width * 0.8 / CGFloat(bars.count), width = step * 0.6
        for (i, bar) in bars.enumerated() {
            for (height, color) in [(bar.mic, NSColor(red: 1, green: 0.42, blue: 0.27, alpha: 1)), (bar.voice, .white)] {
                let h = max(width, height * plate.height)
                let x = plate.minX + plate.width * 0.1 + CGFloat(i) * step + (step - width) / 2
                color.setFill()
                NSBezierPath(roundedRect: NSRect(x: x, y: plate.midY - h / 2, width: width, height: h), xRadius: width / 2, yRadius: width / 2).fill()
            }
        }
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try image.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
    }
}
