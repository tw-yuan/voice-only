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
