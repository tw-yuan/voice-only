import Accelerate
import AVFoundation

/// 用來認得使用者聲音的樣本，以及測試效果用的干擾聲。存在這台 Mac 的 Application Support。
enum Sample: String, CaseIterable, Identifiable {
    case voice, phone, mixed

    var id: String { rawValue }

    var name: String {
        switch self {
        case .voice: "我講話"
        case .phone: "播放 Reels"
        case .mixed: "播放 Reels 加講話"
        }
    }

    var prompt: String {
        switch self {
        case .voice: "今天下班之後，我想先去吃晚餐，再回家打開電腦，跟朋友一起玩遊戲。你們那邊幾點有空？如果時間可以的話，我們九點半集合，記得先把遊戲更新好。"
        case .phone: "用手機喇叭播 Reels，不要說話"
        case .mixed: "用手機喇叭播 Reels，同時像平常聊天一樣說話"
        }
    }

    var seconds: Int { self == .phone ? 10 : 20 }

    static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("local.voice-only/Samples")

    /// 麥克風原音；電腦當時播放的聲音另存成 -ref，之後才能重跑整條處理。
    var file: URL { Self.folder.appendingPathComponent("\(rawValue).wav") }
    var referenceFile: URL { Self.folder.appendingPathComponent("\(rawValue)-ref.wav") }
    var exists: Bool { FileManager.default.fileExists(atPath: file.path) }
}

/// 音訊執行緒寫入、錄滿後由主執行緒存檔。
final class SampleRecorder {
    private static let capacity = Sample.allCases.map(\.seconds).max()! * 48000 / block * block
    private let mic = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private let ref = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private var position = 0, length = 0

    deinit { mic.deallocate(); ref.deallocate() }

    var isRecording: Bool { position < length }
    var progress: Double { length == 0 ? 0 : Double(position) / Double(length) }

    func start(seconds: Int) {
        length = 0
        position = 0
        length = seconds * 48000 / block * block
    }

    func cancel() { length = 0 }

    func add(mic: [Float], ref: [Float]) {
        let position = position
        guard position < length else { return }
        (self.mic + position).update(from: mic, count: block)
        (self.ref + position).update(from: ref, count: block)
        self.position = position + block
    }

    func save(_ sample: Sample) throws {
        try FileManager.default.createDirectory(at: Sample.folder, withIntermediateDirectories: true)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
                                       AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false]
        for (data, url) in [(mic, sample.file), (ref, sample.referenceFile)] {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(position))!
            buffer.frameLength = buffer.frameCapacity
            buffer.floatChannelData![0].update(from: data, count: position)
            try AVAudioFile(forWriting: url, settings: settings).write(from: buffer)
        }
    }
}

/// 讀取本人單獨說話的樣本，讓模型記住。約需兩秒，不要在主執行緒呼叫。
func learnVoice(from file: URL, step: String, enroll: String) -> OpaquePointer? {
    guard let audio = try? AVAudioFile(forReading: file),
          let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)),
          (try? audio.read(into: buffer)) != nil, let data = buffer.floatChannelData else { return nil }
    let down = LowPass(step: 3)
    var low = [Float](), part = [Float](repeating: 0, count: hop)
    for start in stride(from: 0, to: Int(buffer.frameLength) - block + 1, by: block) {
        down.run(Array(UnsafeBufferPointer(start: data[0] + start, count: block)), into: &part)
        low += part
    }
    // 去掉停頓，最多取 10 秒
    let frames = stride(from: 0, to: low.count - 319, by: 320).map { Array(low[$0..<$0 + 320]) }
    let energies = frames.map { vDSP.meanSquare($0) }
    guard !energies.isEmpty else { return nil }
    let threshold = energies.sorted()[energies.count * 95 / 100] / 300   // 比最大聲的部分小 25 dB
    let speech = Array(zip(frames, energies).filter { $1 > threshold }.flatMap(\.0).prefix(160_000))
    guard speech.count >= 32_000, let isolator = isolator_new(step, enroll) else { return nil }
    guard isolator_learn(isolator, speech, Int32(speech.count)) else { isolator_free(isolator); return nil }
    return isolator
}
