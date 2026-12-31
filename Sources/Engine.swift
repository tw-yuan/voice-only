import Accelerate

let hop = 256            // 模型每次吃 16 kHz 的 256 個取樣（16 ms）
let block = hop * 3      // 換算成裝置的 48 kHz

struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// 48 kHz 端的低通濾波，step 3 時同時降到 16 kHz。
final class LowPass {
    static let taps: [Float] = {
        let count = 96, cutoff = 7200.0 / 48000
        let raw = (0..<count).map { i -> Double in
            let x = Double(i) - Double(count - 1) / 2
            let window = 0.54 - 0.46 * cos(2 * .pi * Double(i) / Double(count - 1))
            return sin(2 * .pi * cutoff * x) / (.pi * x) * window
        }
        return raw.map { Float($0 / raw.reduce(0, +)) }
    }()

    private let step: Int
    private let tail = LowPass.taps.count - 1
    private var line = [Float](repeating: 0, count: LowPass.taps.count - 1 + block)

    init(step: Int) { self.step = step }

    func run(_ input: [Float], into output: inout [Float]) {
        line.withUnsafeMutableBufferPointer { buffer in
            let start = buffer.baseAddress!
            input.withUnsafeBufferPointer { (start + tail).update(from: $0.baseAddress!, count: block) }
            vDSP_desamp(start, step, LowPass.taps, &output, vDSP_Length(block / step), vDSP_Length(LowPass.taps.count))
            memmove(start, start + block, tail * MemoryLayout<Float>.size)
        }
    }
}

/// 最近幾秒的音量，音訊執行緒寫、畫面讀。
final class Levels {
    static let capacity = 1024
    private let mic = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private let sent = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private(set) var count = 0

    init() {
        mic.initialize(repeating: 0, count: Self.capacity)
        sent.initialize(repeating: 0, count: Self.capacity)
    }

    deinit { mic.deallocate(); sent.deallocate() }

    func push(mic: Float, sent: Float) {
        self.mic[count % Self.capacity] = mic
        self.sent[count % Self.capacity] = sent
        count += 1
    }

    /// 第 index 個 hop；超出範圍時為 0。
    func at(_ index: Int) -> (mic: Float, sent: Float) {
        guard index >= 0, index < count, index > count - Self.capacity else { return (0, 0) }
        return (mic[index % Self.capacity], sent[index % Self.capacity])
    }
}

/// 試聽用的 10 秒錄音，只放在記憶體。
final class Take {
    static let length = 10 * 16000 / hop * hop
    let mic = UnsafeMutablePointer<Float>.allocate(capacity: length)
    let masked = UnsafeMutablePointer<Float>.allocate(capacity: length)
    let linear = UnsafeMutablePointer<Float>.allocate(capacity: length)
    private(set) var position = length

    deinit { mic.deallocate(); masked.deallocate(); linear.deallocate() }

    var isRecording: Bool { position < Self.length }
    var progress: Double { Double(position) / Double(Self.length) }
    func start() { position = 0 }
    func cancel() { position = Self.length }

    func add(mic: [Float], masked: [Float], linear: [Float]) {
        let position = position
        guard position < Self.length else { return }
        (self.mic + position).update(from: mic, count: hop)
        (self.masked + position).update(from: masked, count: hop)
        (self.linear + position).update(from: linear, count: hop)
        self.position = position + hop
    }
}

final class Canceller {
    enum Mode { case clean, raw, silent }

    private let maskedModel: localvqe_ctx_t, linearModel: localvqe_ctx_t
    private let micDown = LowPass(step: 3), refDown = LowPass(step: 3), voiceUp = LowPass(step: 1)
    private var mic48 = [Float](repeating: 0, count: block), ref48 = [Float](repeating: 0, count: block)
    private var stuffed = [Float](repeating: 0, count: block), out48 = [Float](repeating: 0, count: block)
    private var mic = [Float](repeating: 0, count: hop), ref = [Float](repeating: 0, count: hop)
    private var masked = [Float](repeating: 0, count: hop), linear = [Float](repeating: 0, count: hop)
    /// mask 那一路因為重疊相加晚一個 hop，線性要延後一個 hop 才能混合，否則會有梳狀濾波。
    private var alignedLinear = [Float](repeating: 0, count: hop)
    private var position = 0
    private var blend: Float = 0

    let levels = Levels()
    let take = Take()
    var mode = Mode.clean
    /// mask 的比例：0 只做相減，1 完整套用。
    var strength: Float = 0
    /// 上次讀取後，電腦聲音的最大值。
    var refPeak: Float = 0

    init(masked: String, linear: String) throws {
        func load(_ path: String) -> localvqe_ctx_t {
            let options = localvqe_options_new()
            defer { localvqe_options_free(options) }
            localvqe_options_set_model_path(options, path)
            localvqe_options_set_threads(options, 1)   // 直接在音訊執行緒上跑，不另開執行緒
            return localvqe_new_with_options(options)
        }
        maskedModel = load(masked)
        linearModel = load(linear)
        if maskedModel == 0 || linearModel == 0 { throw Problem("載入模型失敗") }
    }

    deinit { localvqe_free(maskedModel); localvqe_free(linearModel) }

    /// 換裝置後重新學習。只能在音訊停止時呼叫。
    func reset() {
        localvqe_reset(maskedModel)
        localvqe_reset(linearModel)
        for i in 0..<hop { linear[i] = 0 }
    }

    /// 逐取樣寫入這一段、讀出上一段，所以裝置每次給多少取樣都可以，固定延遲 16 ms。
    @inline(__always)
    func exchange(mic: Float, ref: Float) -> Float {
        mic48[position] = mic
        ref48[position] = ref
        let result = out48[position]
        position += 1
        if position == block { position = 0; process() }
        return result
    }

    // shortcut: 模型在即時音訊執行緒上跑，換成單次超過約 10 ms 的模型時要改用獨立執行緒
    private func process() {
        micDown.run(mic48, into: &mic)
        refDown.run(ref48, into: &ref)
        for i in 0..<hop { alignedLinear[i] = linear[i] }
        if localvqe_process_frame_f32(maskedModel, mic, ref, Int32(hop), &masked) != 0
            || localvqe_process_frame_f32(linearModel, mic, ref, Int32(hop), &linear) != 0 {
            masked = mic
            linear = mic
        }
        take.add(mic: mic, masked: masked, linear: alignedLinear)

        let target = strength
        for i in 0..<hop {
            let amount = blend + (target - blend) * Float(i) / Float(hop)
            stuffed[i * 3] = (alignedLinear[i] + (masked[i] - alignedLinear[i]) * amount) * 3
        }
        blend = target
        voiceUp.run(stuffed, into: &out48)
        switch mode {
        case .clean: break
        case .raw: for i in 0..<block { out48[i] = mic48[i] }
        case .silent: for i in 0..<block { out48[i] = 0 }
        }
        refPeak = max(refPeak, vDSP.maximumMagnitude(ref))
        levels.push(mic: vDSP.rootMeanSquare(mic48), sent: vDSP.rootMeanSquare(out48))
    }
}
