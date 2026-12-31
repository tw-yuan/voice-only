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

/// 模型只處理到 8 kHz。低頻用模型的輸出，高頻用原始麥克風，
/// 高頻的音量跟著模型在同一刻壓低的幅度走；沒有喇叭聲時就等於原音。
final class FullBand {
    private let up = LowPass(step: 1)
    private var stuffed = [Float](repeating: 0, count: block)
    private var gain: Float = 1

    func run(_ voice: [Float], mic: [Float], high: [Float], into output: inout [Float]) {
        for i in 0..<hop { stuffed[i * 3] = voice[i] * 3 }
        up.run(stuffed, into: &output)
        let target = min(1, (Self.treble(voice) / (Self.treble(mic) + 1e-12)).squareRoot())
        for i in 0..<block { output[i] += high[i] * (gain + (target - gain) * Float(i) / Float(block)) }
        gain = target
    }

    /// 偏重 4–8 kHz 的能量，拿來推估更高頻該壓低多少。
    private static func treble(_ x: [Float]) -> Float {
        var sum: Float = 0
        for i in 2..<hop {
            let bend = x[i] - 2 * x[i - 1] + x[i - 2]
            sum += bend * bend
        }
        return sum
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
    static let rate = 48000, length = 10 * rate / block * block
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
        (self.mic + position).update(from: mic, count: block)
        (self.masked + position).update(from: masked, count: block)
        (self.linear + position).update(from: linear, count: block)
        self.position = position + block
    }
}

final class Canceller {
    enum Mode { case clean, raw, silent }

    private let maskedModel: localvqe_ctx_t, linearModel: localvqe_ctx_t
    private let micDown = LowPass(step: 3), refDown = LowPass(step: 3), micUp = LowPass(step: 1)
    private let maskedBand = FullBand(), linearBand = FullBand()
    private var mic48 = [Float](repeating: 0, count: block), ref48 = [Float](repeating: 0, count: block)
    private var stuffed = [Float](repeating: 0, count: block), out48 = [Float](repeating: 0, count: block)
    private var mic = [Float](repeating: 0, count: hop), ref = [Float](repeating: 0, count: hop)
    private var masked = [Float](repeating: 0, count: hop), linear = [Float](repeating: 0, count: hop)
    /// mask 那一路因為重疊相加晚一個 hop，線性要延後一個 hop 才能混合，否則會有梳狀濾波。
    private var alignedLinear = [Float](repeating: 0, count: hop)
    /// 上一個 hop 的麥克風與其高頻，和模型輸出對齊。
    private var alignedMic = [Float](repeating: 0, count: hop), alignedHigh = [Float](repeating: 0, count: block)
    private var micLow = [Float](repeating: 0, count: block), high = [Float](repeating: 0, count: block)
    /// 降到 16 kHz 再升回來總共延遲的取樣數。
    private let filterDelay = LowPass.taps.count - 1
    private var micTail = [Float](repeating: 0, count: LowPass.taps.count - 1)
    private var masked48 = [Float](repeating: 0, count: block), linear48 = [Float](repeating: 0, count: block)
    private var position = 0, divergedHops = 0
    private var blend: Float = 0

    let levels = Levels()
    let take = Take()
    let sampler = SampleRecorder()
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

    /// 重新學習喇叭到麥克風的路徑。只能在音訊停止時，或由音訊執行緒自己呼叫。
    func reset() {
        localvqe_reset(maskedModel)
        localvqe_reset(linearModel)
        divergedHops = 0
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
        for i in 0..<hop { alignedMic[i] = mic[i] }
        for i in 0..<block { alignedHigh[i] = high[i] }
        micDown.run(mic48, into: &mic)
        refDown.run(ref48, into: &ref)
        // 低於 -80 dBFS 就當成完全無聲，否則濾波器會拿使用者的聲音亂學，音樂一開始就爆音
        if vDSP.maximumMagnitude(ref) < 1e-4 { for i in 0..<hop { ref[i] = 0 } }
        for i in 0..<hop { alignedLinear[i] = linear[i] }
        if localvqe_process_frame_f32(maskedModel, mic, ref, Int32(hop), &masked) != 0
            || localvqe_process_frame_f32(linearModel, mic, ref, Int32(hop), &linear) != 0 {
            masked = mic
            linear = mic
        }
        let isDiverging = keepBelowMic(&alignedLinear)
        keepBelowMic(&masked)
        divergedHops = isDiverging ? divergedHops + 1 : 0
        if divergedHops >= 6 { reset() }   // 約 0.1 秒都沒好轉，重新學習比等它收斂快
        splitHigh()
        maskedBand.run(masked, mic: alignedMic, high: alignedHigh, into: &masked48)
        linearBand.run(alignedLinear, mic: alignedMic, high: alignedHigh, into: &linear48)
        take.add(mic: mic48, masked: masked48, linear: linear48)
        sampler.add(mic: mic48, ref: ref48)

        let target = strength
        for i in 0..<block {
            let amount = blend + (target - blend) * Float(i) / Float(block)
            out48[i] = linear48[i] + (masked48[i] - linear48[i]) * amount
        }
        blend = target
        switch mode {
        case .clean: break
        case .raw: for i in 0..<block { out48[i] = mic48[i] }
        case .silent: for i in 0..<block { out48[i] = 0 }
        }
        refPeak = max(refPeak, vDSP.maximumMagnitude(ref))
        levels.push(mic: vDSP.rootMeanSquare(mic48), sent: vDSP.rootMeanSquare(out48))
    }

    /// 消除只會讓聲音變小。反而比麥克風大聲，就是濾波器發散（LocalVQE issue #19），這一段改用原音。
    @discardableResult
    private func keepBelowMic(_ voice: inout [Float]) -> Bool {
        guard vDSP.sumOfSquares(voice) > vDSP.sumOfSquares(alignedMic) * 1.01 + 1e-9 else { return false }
        voice = alignedMic
        return true
    }

    /// 高頻 = 延遲過的麥克風 - 降取樣後還留著的部分，兩者相加剛好是原音。
    private func splitHigh() {
        for i in 0..<block { stuffed[i] = i % 3 == 0 ? mic[i / 3] * 3 : 0 }
        micUp.run(stuffed, into: &micLow)
        for i in 0..<block { high[i] = (i < filterDelay ? micTail[i] : mic48[i - filterDelay]) - micLow[i] }
        for i in 0..<filterDelay { micTail[i] = mic48[block - filterDelay + i] }
    }
}
