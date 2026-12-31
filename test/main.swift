// 檢查取樣率轉換與消除效果，並輸出各畫面的截圖。不使用麥克風，也不播放聲音。
import Accelerate
import AVFoundation
import SwiftUI

setvbuf(stdout, nil, _IOLBF, 0)

func expect(_ passed: Bool, _ failure: String) {
    if !passed { print("失敗：\(failure)"); exit(1) }
}

func gain(_ frequency: Double) -> Float {
    let down = LowPass(step: 3), up = LowPass(step: 1)
    var low = [Float](repeating: 0, count: hop), high = [Float](repeating: 0, count: block)
    for round in 0..<8 {
        down.run((0..<block).map { Float(sin(2 * .pi * frequency * Double(round * block + $0) / 48000)) }, into: &low)
        var stuffed = [Float](repeating: 0, count: block)
        for i in 0..<hop { stuffed[i * 3] = low[i] * 3 }
        up.run(stuffed, into: &high)
    }
    return vDSP.rootMeanSquare(high) * Float(2).squareRoot()
}
expect(abs(gain(1000) - 1) < 0.02, "1 kHz 音量改變：\(gain(1000))")
expect(gain(11000) < 0.01, "11 kHz 沒有濾掉：\(gain(11000))")

func load(_ name: String) throws -> [Float] {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: "test/data/\(name).wav"))
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buffer)
    return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
}

/// 送進整條路徑（48 kHz 進、48 kHz 出），回傳輸出。
func run(_ canceller: Canceller, _ mic: [Float], _ ref: [Float]) -> [Float] {
    let micUp = LowPass(step: 1), refUp = LowPass(step: 1)
    var output = [Float](), a = [Float](repeating: 0, count: block), b = a
    output.reserveCapacity(mic.count * 3)
    for start in stride(from: 0, to: mic.count - hop + 1, by: hop) {
        var x = [Float](repeating: 0, count: block), y = x
        for i in 0..<hop { x[i * 3] = mic[start + i] * 3; y[i * 3] = ref[start + i] * 3 }
        micUp.run(x, into: &a)
        refUp.run(y, into: &b)
        for i in 0..<block { output.append(canceller.exchange(mic: a[i], ref: b[i])) }
    }
    return output
}

func decibels(_ x: ArraySlice<Float>) -> Float { 20 * log10(vDSP.rootMeanSquare(x) + 1e-9) }

let canceller = try Canceller(masked: "models/localvqe-v1.4-aec-200K-f32.gguf", linear: "models/localvqe-v1.4-aec-2.7K-f32.gguf")
let mic = try load("mic"), ref = try load("ref")
let musicOnly = 3 * 48000..<8 * 48000
var previous: Float = 0
for slider in [0, AppModel.defaultStrength, 1] {
    canceller.reset()
    canceller.strength = AppModel.maskAmount(slider)
    let output = run(canceller, mic, ref)
    let change = decibels(output[musicOnly]) - decibels(mic[3 * 16000..<8 * 16000])
    print(String(format: "力道 %.2f：只有音樂時 %.1f dB", slider, change))
    expect(change < previous - 2, "力道 \(slider) 沒有比較乾淨")
    previous = change
}
canceller.mode = .raw
let raw = run(canceller, Array(mic[0..<16000]), Array(ref[0..<16000]))
let rawChange = decibels(raw[24000..<47000]) - decibels(mic[8000..<16000])
expect(abs(rawChange) < 1, "原音直送改變了音量：\(rawChange) dB")
canceller.mode = .silent
expect(run(canceller, Array(mic[0..<16000]), Array(ref[0..<16000])).suffix(4800).allSatisfy { $0 == 0 }, "靜音時還有聲音")
canceller.mode = .clean
canceller.strength = AppModel.maskAmount(AppModel.defaultStrength)
_ = run(canceller, Array(mic[(5 * 16000)..<(13 * 16000)]), Array(ref[(5 * 16000)..<(13 * 16000)]))

@MainActor func shoot(_ name: String, dark: Bool = false, _ view: some View) {
    let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
    window.contentView = host
    window.setContentSize(host.fittingSize)
    RunLoop.main.run(until: .now + 0.4)
    let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: image)
    try! image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "test/shots/\(name).png"))
}

MainActor.assumeIsolated {
    NSApplication.shared.setActivationPolicy(.prohibited)
    canceller.take.start()
    _ = run(canceller, Array(mic[(4 * 16000)..<(15 * 16000)]), Array(ref[(4 * 16000)..<(15 * 16000)]))
    expect(!canceller.take.isRecording, "10 秒錄音沒有錄滿")
    func similarity(_ lag: Int) -> Float {
        (5 * 16000..<9 * 16000).reduce(0) { $0 + canceller.take.masked[$1] * canceller.take.linear[$1 + lag] }
    }
    let best = stride(from: -512, through: 512, by: 32).max { similarity($0) < similarity($1) }!
    expect(best == 0, "兩路混合前差了 \(best) 個取樣")
    let store = UserDefaults(suiteName: "voice-only-test")!
    store.removePersistentDomain(forName: "voice-only-test")
    let model = AppModel(store: store)
    model.pose(.starting, canceller: nil)
    model.pose(.running, canceller: canceller)
    shoot("setup", MainWindow(model: model))
    model.pose(.noBlackHole, canceller: nil)
    shoot("setup-missing", dark: true, MainWindow(model: model))
    model.pose(.failed("這支麥克風不支援 48 kHz"), canceller: nil)
    shoot("setup-failed", MainWindow(model: model))
    model.setupDone = true
    model.pose(.running, canceller: canceller, hearing: true, discord: true)
    shoot("live", MainWindow(model: model))
    shoot("live-dark", dark: true, MainWindow(model: model))
    shoot("panel", Panel(model: model) {})
    model.enabled = false
    shoot("panel-off", dark: true, Panel(model: model) {})
    model.enabled = true
    model.pose(.running, canceller: canceller, recording: true)
    model.tab = .listen
    shoot("listen-recording", dark: true, MainWindow(model: model))
    model.pose(.running, canceller: canceller)
    shoot("listen", MainWindow(model: model))
    model.pose(.running, canceller: canceller, take: true, playing: .after)
    shoot("listen-ready", MainWindow(model: model))
    model.tab = .settings
    shoot("settings", dark: true, MainWindow(model: model))
    for symbol in ["waveform", "waveform.slash", "exclamationmark.triangle", "record.circle"] {
        expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "沒有圖示 \(symbol)")
    }
    store.removePersistentDomain(forName: "voice-only-test")
}
print("全部通過")
