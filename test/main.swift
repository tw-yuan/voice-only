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

/// 送進整條路徑，回傳輸出。
func run(_ canceller: Canceller, _ mic: ArraySlice<Float>, _ ref: ArraySlice<Float>) -> [Float] {
    zip(mic, ref).map { canceller.exchange(mic: $0, ref: $1) }
}

func decibels(_ x: ArraySlice<Float>) -> Float { 20 * log10(vDSP.rootMeanSquare(x) + 1e-9) }

/// 只看 8 kHz 以上。
func treble(_ x: ArraySlice<Float>) -> Float {
    let x = Array(x), edge = Array(vDSP.convolve(x, withKernel: LowPass.taps))
    let delay = LowPass.taps.count / 2
    return decibels(zip(x[delay...], edge).map { $0 - $1 }[...])
}

let second = Take.rate, delay = 3 * block + LowPass.taps.count - 1
let canceller = try Canceller(masked: "models/localvqe-v1.4-aec-200K-f32.gguf", linear: "models/localvqe-v1.4-aec-2.7K-f32.gguf")
let mic = try load("mic48"), ref = try load("ref48"), voice = try load("voice48")
let musicOnly = 3 * second..<8 * second
canceller.waitsForResult = true

// 電腦沒有聲音時，輸出必須等於延遲後的麥克風，包含高頻與房間感
let silence = [Float](repeating: 0, count: voice.count), room = voice.map { $0 + Float.random(in: -0.001...0.001) }
for slider in [0, AppModel.defaultStrength, 1] {
    canceller.reset()
    canceller.strength = AppModel.maskAmount(slider)
    let output = run(canceller, room[...], silence[...])
    let talk = 9 * second..<12 * second
    let error = zip(output[talk], room[(talk.lowerBound - delay)..<(talk.upperBound - delay)]).map { $0 - $1 }
    let difference = decibels(error[...]) - decibels(room[talk])
    print(String(format: "力道 %.2f：沒放音樂時，和原音的差異 %.1f dB", slider, difference))
    expect(difference < -20, "沒放音樂時聲音被改變了")
}

var previous: Float = 0
for slider in [0, AppModel.defaultStrength, 1] {
    canceller.reset()
    canceller.strength = AppModel.maskAmount(slider)
    let output = run(canceller, mic[...], ref[...])
    let change = decibels(output[musicOnly]) - decibels(mic[musicOnly])
    print(String(format: "力道 %.2f：只有音樂時 %.1f dB，其中高頻 %.1f dB", slider, change, treble(output[musicOnly]) - treble(mic[musicOnly])))
    expect(change < previous - 2, "力道 \(slider) 沒有比較乾淨")
    previous = change
}
// 電腦幾乎沒聲音時先說話，之後音樂才開始：輸出不能突然比麥克風大聲
let talkOnly = voice[(8 * second)..<(16 * second)], start = 2 * talkOnly.count
let lateMic = Array(talkOnly + talkOnly + mic[..<(8 * second)])
let lateRef = (0..<start).map { _ in Float.random(in: -1e-6...1e-6) } + ref[..<(8 * second)]
for slider in [0, AppModel.defaultStrength, 1] {
    canceller.reset()
    canceller.strength = AppModel.maskAmount(slider)
    let output = run(canceller, lateMic[...], lateRef[...])
    let excess = stride(from: start, to: output.count - second / 2 - delay, by: second / 2).map {
        decibels(output[($0 + delay)..<($0 + delay + second / 2)]) - decibels(lateMic[$0..<($0 + second / 2)])
    }.max()!
    let settled = (start + 2 * second)..<(start + 7 * second)
    let change = decibels(output[settled]) - decibels(lateMic[settled])
    print(String(format: "力道 %.2f：音樂晚開始時，最多比麥克風大 %.1f dB，2 秒後音樂 %.1f dB", slider, excess, change))
    expect(change < -10, "音樂晚開始時沒有恢復消除")
    expect(excess < 1, "音樂開始時爆音")
}
canceller.mode = .raw
let raw = run(canceller, mic[..<second], ref[..<second])
let rawChange = decibels(raw[(second / 2 + 2 * block)...]) - decibels(mic[(second / 2)..<second])
expect(abs(rawChange) < 1, "原音直送改變了音量：\(rawChange) dB")
// 只留本人：記住 near 的聲音，留下他、去掉 other。音色相近的兩個人分不開，是模型本身的限制
let clock = ContinuousClock()
var learned: OpaquePointer?
let learning = clock.measure {
    learned = learnVoice(from: URL(fileURLWithPath: "test/data/near.wav"), step: "models/isolator/step.onnx", enroll: "models/isolator/enroll.onnx")
}
expect(learned != nil, "沒有學會聲音")
canceller.use(learned)
canceller.isolates = true
canceller.mode = .clean
let other = try load("other48"), isolationDelay = delay + Canceller.isolationDelay * 3
let quiet = [Float](repeating: 0, count: max(voice.count, other.count))
let onlyOther = run(canceller, other[...], quiet[..<other.count])
let listening = (2 * second)..<(12 * second)
let otherChange = decibels(onlyOther[listening]) - decibels(other[listening])
var kept = [Float]()
let took = clock.measure { kept = run(canceller, voice[...], quiet[..<voice.count]) }
let talk = (8 * second)..<(16 * second), late = (talk.lowerBound + isolationDelay)..<(talk.upperBound + isolationDelay)
let voiceChange = decibels(kept[late]) - decibels(voice[talk]), trebleChange = treble(kept[late]) - treble(voice[talk])
print(String(format: "只留本人：別人 %.1f dB，本人 %.1f dB（高頻 %.1f dB）", otherChange, voiceChange, trebleChange))
print("學習 \(learning)，每 16 ms 的聲音處理 \(took / (voice.count / block))")
expect(otherChange < -20, "沒有去掉別人的聲音")
expect(abs(voiceChange) < 1.5, "本人的聲音被改變了")
canceller.isolates = false
canceller.mode = .silent
expect(run(canceller, mic[..<second], ref[..<second]).suffix(4800).allSatisfy { $0 == 0 }, "靜音時還有聲音")
canceller.mode = .clean
canceller.strength = AppModel.maskAmount(AppModel.defaultStrength)
_ = run(canceller, mic[(5 * second)..<(13 * second)], ref[(5 * second)..<(13 * second)])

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
    _ = run(canceller, mic[(4 * second)..<(15 * second)], ref[(4 * second)..<(15 * second)])
    expect(!canceller.take.isRecording, "10 秒錄音沒有錄滿")
    func similarity(_ lag: Int) -> Float {
        stride(from: 5 * second, to: 9 * second, by: 3).reduce(0) { $0 + canceller.take.masked[$1] * canceller.take.linear[$1 + lag] }
    }
    let best = stride(from: -2 * block, through: 2 * block, by: 96).max { similarity($0) < similarity($1) }!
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
    model.pose(.running, canceller: canceller, hearing: true, discord: true, person: .known)
    shoot("live", MainWindow(model: model))
    shoot("live-dark", dark: true, MainWindow(model: model))
    shoot("panel", Panel(model: model) {})
    model.pose(.running, canceller: canceller)
    model.enabled = false
    shoot("panel-off", dark: true, Panel(model: model) {})
    model.enabled = true
    model.pose(.running, canceller: canceller, recording: true)
    model.tab = .listen
    shoot("listen-recording", dark: true, MainWindow(model: model))
    model.pose(.running, canceller: canceller)
    shoot("listen", MainWindow(model: model))
    model.pose(.running, canceller: canceller, take: true, playing: .after, person: .known)
    shoot("listen-ready", MainWindow(model: model))
    model.pose(.running, canceller: canceller, samples: [.voice], person: .known)
    model.tab = .voice
    shoot("voice", MainWindow(model: model))
    model.pose(.running, canceller: canceller, samples: [.voice], recordingSample: .voice)
    shoot("voice-recording", dark: true, MainWindow(model: model))
    model.tab = .settings
    shoot("settings", dark: true, MainWindow(model: model))
    for symbol in ["waveform", "waveform.slash", "exclamationmark.triangle", "record.circle"] {
        expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "沒有圖示 \(symbol)")
    }
    store.removePersistentDomain(forName: "voice-only-test")
}
print("全部通過")
