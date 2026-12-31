import Accelerate
import Foundation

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

/// 固定延遲，用來對齊兩路聲音。
final class Delay {
    private var line: [Float]
    private var position = 0

    init(_ count: Int) { line = [Float](repeating: 0, count: count) }

    func run(_ input: [Float], into output: inout [Float]) {
        for i in input.indices {
            (output[i], line[position]) = (line[position], input[i])
            position = (position + 1) % line.count
        }
    }
}

/// 最近幾秒的音量，處理執行緒寫、畫面讀。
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
    /// 只留本人的版本；還沒學過聲音時和消除後相同。
    let isolated = UnsafeMutablePointer<Float>.allocate(capacity: length)
    private(set) var position = length

    deinit { mic.deallocate(); masked.deallocate(); linear.deallocate(); isolated.deallocate() }

    var isRecording: Bool { position < Self.length }
    var progress: Double { Double(position) / Double(Self.length) }
    func start() { position = 0 }
    func cancel() { position = Self.length }

    func add(mic: [Float], masked: [Float], linear: [Float], isolated: [Float]) {
        let position = position
        guard position < Self.length else { return }
        (self.mic + position).update(from: mic, count: block)
        (self.masked + position).update(from: masked, count: block)
        (self.linear + position).update(from: linear, count: block)
        (self.isolated + position).update(from: isolated, count: block)
        self.position = position + block
    }
}

/// 音訊執行緒每 16 ms 交出一段、拿回上一段的結果，模型都在另一條執行緒上跑。
/// App 執行期間只有一個，不會釋放。
final class Canceller {
    enum Mode { case clean, raw, silent }

    // 音訊執行緒專用
    private var micIn = [Float](repeating: 0, count: block), refIn = [Float](repeating: 0, count: block)
    private var outNow = [Float](repeating: 0, count: block)
    private var position = 0

    // 以下由拿到 idle 的人使用
    private let idle = DispatchSemaphore(value: 1), ready = DispatchSemaphore(value: 0)
    private let maskedModel: localvqe_ctx_t, linearModel: localvqe_ctx_t
    private var isolator: OpaquePointer?
    private let micDown = LowPass(step: 3), refDown = LowPass(step: 3), micUp = LowPass(step: 1)
    private let maskedBand = FullBand(), linearBand = FullBand(), isolatedBand = FullBand()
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
    private var divergedHops = 0
    private var blend: Float = 0

    // 只留本人：模型每次吃 160 個取樣，加上它自己的一個 hop，總共晚 320 個
    static let isolationDelay = 2 * Int(ISOLATOR_HOP)
    private let micDelay = Delay(isolationDelay), highDelay = Delay(isolationDelay * 3)
    private var clean = [Float](repeating: 0, count: hop), voice = [Float](repeating: 0, count: hop)
    private var lateMic = [Float](repeating: 0, count: hop), lateHigh = [Float](repeating: 0, count: block)
    private var isolated48 = [Float](repeating: 0, count: block)
    private var isolatorIn = [Float](repeating: 0, count: Int(ISOLATOR_HOP)), isolatorOut = [Float](repeating: 0, count: Int(ISOLATOR_HOP))
    private var isolatorPosition = 0
    private var wasIsolating = false

    let levels = Levels()
    let take = Take()
    let sampler = SampleRecorder()
    var mode = Mode.clean
    /// 只留本人的聲音；要先 learn。
    var isolates = false
    /// mask 的比例：0 只做相減，1 完整套用。
    var strength: Float = 0
    /// 上次讀取後，電腦聲音的最大值。
    var refPeak: Float = 0
    /// 來不及處理而送出靜音的段數。
    private(set) var lateBlocks = 0
    /// 測試時不即時播放，要等每一段算完。
    var waitsForResult = false

    init(masked: String, linear: String) throws {
        func load(_ path: String) -> localvqe_ctx_t {
            let options = localvqe_options_new()
            defer { localvqe_options_free(options) }
            localvqe_options_set_model_path(options, path)
            localvqe_options_set_threads(options, 1)   // 模型很小，不另開執行緒
            return localvqe_new_with_options(options)
        }
        maskedModel = load(masked)
        linearModel = load(linear)
        if maskedModel == 0 || linearModel == 0 { throw Problem("載入模型失敗") }
        let thread = Thread { [self] in
            Self.becomeRealtime()
            while true {
                ready.wait()
                process()
                idle.signal()
            }
        }
        thread.name = "處理聲音"
        thread.start()
    }

    /// 告訴系統這條執行緒每 16 ms 要在期限內做完，忙碌時才不會被插隊。
    private static func becomeRealtime() {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        let millisecond = UInt32(1_000_000 * UInt64(base.denom) / UInt64(base.numer))
        var policy = thread_time_constraint_policy_data_t(period: 16 * millisecond, computation: 8 * millisecond,
                                                          constraint: 15 * millisecond, preemptible: 1)
        let count = MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size
        _ = withUnsafeMutablePointer(to: &policy) {
            $0.withMemoryRebound(to: integer_t.self, capacity: count) {
                thread_policy_set(pthread_mach_thread_np(pthread_self()), thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY),
                                  $0, mach_msg_type_number_t(count))
            }
        }
    }

    // MARK: 主執行緒

    /// 換裝置後重新學習喇叭到麥克風的路徑。
    func reset() {
        idle.wait()
        relearn()
        wasIsolating = false
        idle.signal()
    }

    /// 換成已經學會本人聲音的模型；nil 代表沒有。
    func use(_ learned: OpaquePointer?) {
        idle.wait()
        let old = isolator
        isolator = learned
        wasIsolating = false
        idle.signal()
        if let old { isolator_free(old) }
    }

    // MARK: 音訊執行緒

    /// 逐取樣寫入這一段、讀出上一段，所以裝置每次給多少取樣都可以。
    @inline(__always)
    func exchange(mic: Float, ref: Float) -> Float {
        micIn[position] = mic
        refIn[position] = ref
        let result = outNow[position]
        position += 1
        if position == block { position = 0; handOver() }
        return result
    }

    private func handOver() {
        guard idle.wait(timeout: waitsForResult ? .distantFuture : .now()) == .success else {
            for i in 0..<block { outNow[i] = 0 }
            lateBlocks += 1
            return
        }
        for i in 0..<block {
            outNow[i] = out48[i]
            mic48[i] = micIn[i]
            ref48[i] = refIn[i]
        }
        ready.signal()
    }

    // MARK: 處理執行緒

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
        if divergedHops >= 6 { relearn() }   // 約 0.1 秒都沒好轉，重新學習比等它收斂快
        splitHigh()
        maskedBand.run(masked, mic: alignedMic, high: alignedHigh, into: &masked48)
        linearBand.run(alignedLinear, mic: alignedMic, high: alignedHigh, into: &linear48)

        let mode = mode, isRecording = take.isRecording, target = strength
        for i in 0..<block {
            let amount = blend + (target - blend) * Float(i) / Float(block)
            out48[i] = mode == .raw ? mic48[i] : linear48[i] + (masked48[i] - linear48[i]) * amount
        }
        let isIsolating = isolator != nil && (isolates || isRecording)
        if isIsolating {
            for i in 0..<hop {
                let amount = blend + (target - blend) * Float(i) / Float(hop)
                clean[i] = mode == .raw ? alignedMic[i] : alignedLinear[i] + (masked[i] - alignedLinear[i]) * amount
            }
            isolate()
        }
        wasIsolating = isIsolating
        blend = target
        if isRecording { take.add(mic: mic48, masked: masked48, linear: linear48, isolated: isIsolating ? isolated48 : out48) }
        sampler.add(mic: mic48, ref: ref48)

        if isIsolating && isolates { for i in 0..<block { out48[i] = isolated48[i] } }
        if mode == .silent { for i in 0..<block { out48[i] = 0 } }
        refPeak = max(refPeak, vDSP.maximumMagnitude(ref))
        levels.push(mic: vDSP.rootMeanSquare(mic48), sent: vDSP.rootMeanSquare(out48))
    }

    private func isolate() {
        if !wasIsolating { isolator_rewind(isolator) }
        for i in 0..<hop {
            isolatorIn[isolatorPosition] = clean[i]
            voice[i] = isolatorOut[isolatorPosition]
            isolatorPosition += 1
            if isolatorPosition == Int(ISOLATOR_HOP) {
                isolatorPosition = 0
                isolator_step(isolator, isolatorIn, &isolatorOut)
            }
        }
        micDelay.run(alignedMic, into: &lateMic)
        highDelay.run(alignedHigh, into: &lateHigh)
        isolatedBand.run(voice, mic: lateMic, high: lateHigh, into: &isolated48)
    }

    private func relearn() {
        localvqe_reset(maskedModel)
        localvqe_reset(linearModel)
        divergedHops = 0
        for i in 0..<hop { linear[i] = 0 }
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
