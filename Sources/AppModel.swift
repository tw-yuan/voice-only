import AppKit
import AVFoundation
import ServiceManagement

@MainActor @Observable
final class AppModel {
    enum Tab: String, CaseIterable { case live = "即時", voice = "我的聲音", listen = "試聽", settings = "設定" }
    enum Phase: Equatable { case starting, noPermission, noBlackHole, failed(String), running }
    enum SystemAudio { case unknown, testing, heard, blocked }
    enum Playing { case before, after }
    enum Person { case unknown, learning, known, failed }
    struct Microphone: Identifiable, Hashable { let id, name: String }

    nonisolated static let defaultStrength = 0.4

    /// 滑桿以「mask 最多壓低幾 dB」等距分布；直接用比例的話，變化會全擠在右端。預設約 13 dB。
    nonisolated static func maskAmount(_ slider: Double) -> Float { Float((1 - pow(10, -1.5 * slider)) / (1 - pow(10, -1.5))) }

    var tab = Tab.live
    var enabled: Bool { didSet { store.set(!enabled, forKey: "paused"); applyMode() } }
    var strength: Double { didSet { store.set(strength, forKey: "strength"); canceller?.strength = Self.maskAmount(strength) } }
    var isolates: Bool { didSet { store.set(isolates, forKey: "isolates"); applyMode() } }
    /// 空字串代表跟隨系統預設。
    var microphone: String { didSet { store.set(microphone, forKey: "microphone"); if microphone != oldValue { start() } } }
    var setupDone: Bool { didSet { store.set(setupDone, forKey: "setupDone") } }
    var launchAtLogin = SMAppService.mainApp.status == .enabled {
        didSet { if launchAtLogin != oldValue { applyLaunchAtLogin() } }
    }

    private(set) var microphones: [Microphone] = []
    private(set) var phase = Phase.starting
    private(set) var systemAudio = SystemAudio.unknown
    private(set) var person = Person.unknown
    private(set) var isHearingComputer = false
    private(set) var discordIsListening = false
    private(set) var isRecording = false
    private(set) var hasTake = false
    private(set) var playing: Playing?
    private(set) var recordingSample: Sample?
    private(set) var playingSample: Sample?
    private(set) var samples = Set(Sample.allCases.filter(\.exists))
    var isDeletingSamples = false

    private(set) var canceller: Canceller?
    private var route: Route?
    private var player: Player?
    private var samplePlayer: AVAudioPlayer?
    /// 目前實際使用的麥克風。
    private var activeMicrophone = ""
    private var ticks = 0
    private var lastHop = -1
    private var stalls = 0
    private let store: UserDefaults

    init(store: UserDefaults = .standard) {
        self.store = store
        enabled = !store.bool(forKey: "paused")
        strength = store.object(forKey: "strength") as? Double ?? Self.defaultStrength
        isolates = store.object(forKey: "isolates") as? Bool ?? true
        microphone = store.string(forKey: "microphone") ?? ""
        setupDone = store.bool(forKey: "setupDone")
    }

    var isRunning: Bool { phase == .running }
    var hasBlackHole: Bool {
        switch phase {
        case .running, .failed: true
        case .starting, .noPermission, .noBlackHole: false
        }
    }

    var headline: String {
        switch phase {
        case .starting: "啟動中"
        case .noPermission: "沒有麥克風權限"
        case .noBlackHole: "找不到 BlackHole 2ch"
        case .failed(let reason): reason
        case .running:
            if isolates && person == .known { "只留你的聲音" }
            else if !enabled { "原音直送" }
            else if isHearingComputer { "正在去除喇叭聲" }
            else { systemAudio == .heard ? "電腦沒有播放聲音" : "還沒收到電腦聲音" }
        }
    }

    var personHeadline: String {
        switch person {
        case .unknown: "讓它認得你"
        case .learning: "正在記住你的聲音"
        case .known: "已經認得你"
        case .failed: "聲音太短或太小聲，請重錄"
        }
    }

    // MARK: 音訊

    func launch() async {
        refreshMicrophones()
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshMicrophones() }
            }
        }
        await requestMicrophone()
        while !Task.isCancelled {
            tick()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    func requestMicrophone() async {
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        start()
    }

    func start() {
        stopPlaying()
        canceller?.take.cancel()
        canceller?.sampler.cancel()
        isRecording = false
        recordingSample = nil
        route = nil
        lastHop = -1
        stalls = 0
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { phase = .noPermission; return }
        guard HAL.device(HAL.blackHole) != nil else { phase = .noBlackHole; return }
        do {
            let engine = try canceller ?? Canceller(masked: Self.model("masked"), linear: Self.model("linear"))
            canceller = engine
            engine.reset()
            engine.strength = Self.maskAmount(strength)
            if person == .unknown { learn() }
            applyMode()
            activeMicrophone = try wantedMicrophone()
            route = try Route(microphone: activeMicrophone, canceller: engine)
            phase = .running
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// 選定的麥克風；不在時退回系統預設。
    private func wantedMicrophone() throws -> String { HAL.device(microphone) != nil ? microphone : try HAL.defaultMicrophone() }

    private static func model(_ name: String) -> String {
        Bundle.main.path(forResource: name, ofType: "gguf") ?? Bundle.main.path(forResource: name, ofType: "onnx") ?? ""
    }

    private func applyMode() {
        canceller?.mode = playing != nil || playingSample != nil ? .silent : enabled ? .clean : .raw
        canceller?.isolates = isolates
        player?.isolated = isolates && person == .known
    }

    /// 每秒檢查一次；音訊停住（睡眠喚醒、裝置變更）就重新啟動。
    private func tick() {
        ticks += 1
        discordIsListening = HAL.discordIsListening()
        guard let canceller, isRunning else {
            if phase == .noBlackHole, HAL.device(HAL.blackHole) != nil { start() }
            if phase == .noPermission, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { start() }
            if case .failed = phase, ticks % 5 == 0 { start() }
            return
        }
        // 麥克風拔掉時，Core Audio 會改拿 BlackHole 當輸入而不報錯，所以要自己比對
        if (try? wantedMicrophone()) != activeMicrophone { return start() }
        if let player, !player.isRunning { stopPlaying() }
        if let samplePlayer, !samplePlayer.isPlaying { stopPlaying() }
        if let sample = recordingSample, !canceller.sampler.isRecording { finish(sample) }
        isHearingComputer = canceller.refPeak > 0.0005
        if canceller.refPeak > 0 { systemAudio = .heard }
        canceller.refPeak = 0
        if isRecording, !canceller.take.isRecording { isRecording = false; hasTake = true }
        stalls = canceller.levels.count == lastHop ? stalls + 1 : 0
        lastHop = canceller.levels.count
        if stalls >= 3 { start() }
    }

    private func refreshMicrophones() {
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
        let hidden = [kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate]
        microphones = found.filter { !hidden.contains(UInt32(bitPattern: $0.transportType)) }
            .map { Microphone(id: $0.uniqueID, name: $0.localizedName) }
    }

    /// 由另一個程式發出一聲提示音；聽得到就代表系統音訊權限正常。
    func testSystemAudio() async {
        if systemAudio == .blocked { start() }   // 剛允許權限，要重建擷取
        systemAudio = .testing
        canceller?.refPeak = 0
        let sound = Process()
        sound.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        sound.arguments = ["/System/Library/Sounds/Glass.aiff"]
        try? sound.run()
        try? await Task.sleep(for: .seconds(2.5))
        if systemAudio == .testing { systemAudio = (canceller?.refPeak ?? 0) > 0 ? .heard : .blocked }
    }

    // MARK: 試聽

    func record() {
        stopPlaying()
        hasTake = false
        isRecording = true
        canceller?.take.start()
    }

    func play(_ version: Playing) {
        guard let canceller, playing != version else { return stopPlaying() }
        do {
            if player == nil { player = try Player(take: canceller.take, canceller: canceller) }
            player?.cleaned = version == .after
            playing = version
            applyMode()
        } catch {
            stopPlaying()
        }
    }

    func stopPlaying() {
        player = nil
        playing = nil
        samplePlayer = nil
        playingSample = nil
        applyMode()
    }

    // MARK: 聲音樣本

    func record(_ sample: Sample) {
        stopPlaying()
        recordingSample = sample
        canceller?.sampler.start(seconds: sample.seconds)
    }

    func cancelSample() {
        canceller?.sampler.cancel()
        recordingSample = nil
    }

    private func finish(_ sample: Sample) {
        recordingSample = nil
        do {
            try canceller?.sampler.save(sample)
            samples.insert(sample)
            if sample == .voice { learn() }
        } catch {
            NSLog("儲存聲音樣本失敗：%@", error.localizedDescription)
        }
    }

    func play(_ sample: Sample) {
        let wasPlaying = playingSample == sample
        stopPlaying()
        guard !wasPlaying, let player = try? AVAudioPlayer(contentsOf: sample.file), player.play() else { return }
        samplePlayer = player
        playingSample = sample
        applyMode()
    }

    /// 在背景讓模型記住本人的聲音，完成前沿用原本的。
    private func learn() {
        guard Sample.voice.exists, let canceller else { return }
        person = .learning
        let step = Self.model("isolator"), enroll = Self.model("isolator-enroll")
        Task {
            let learned = await Task.detached(priority: .userInitiated) { learnVoice(from: Sample.voice.file, step: step, enroll: enroll).map(Learned.init) }.value
            canceller.use(learned?.isolator)
            person = learned == nil ? .failed : .known
            applyMode()
        }
    }

    private struct Learned: @unchecked Sendable { let isolator: OpaquePointer }

    func deleteSamples() {
        stopPlaying()
        canceller?.use(nil)
        person = .unknown
        try? FileManager.default.removeItem(at: Sample.folder)
        samples = Set(Sample.allCases.filter(\.exists))
    }

    // MARK: 系統

    private func applyLaunchAtLogin() {
        do {
            if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("登入時啟動設定失敗：%@", error.localizedDescription)
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    enum Link: String {
        case microphone = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case systemAudio = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        case blackHole = "https://existential.audio/blackhole/"
    }

    func open(_ link: Link) { NSWorkspace.shared.open(URL(string: link.rawValue)!) }

    func openDiscord() {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: HAL.discord) else { return }
        NSWorkspace.shared.openApplication(at: app, configuration: .init())
    }
}

/// 循環播放試聽錄音；力道直接讀目前的滑桿，所以能邊聽邊調。
final class Player {
    private final class Choice { var cleaned = true, isolated = false }

    private let choice = Choice()
    private let engine = AVAudioEngine()
    var isRunning: Bool { engine.isRunning }
    var cleaned: Bool { get { choice.cleaned } set { choice.cleaned = newValue } }
    var isolated: Bool { get { choice.isolated } set { choice.isolated = newValue } }

    init(take: Take, canceller: Canceller) throws {
        var position = 0
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(Take.rate), channels: 1)!
        let source = AVAudioSourceNode(format: format) { [choice] _, _, frames, output in
            let data = UnsafeMutableAudioBufferListPointer(output)[0].mData!.assumingMemoryBound(to: Float.self)
            let amount = canceller.strength
            for i in 0..<Int(frames) {
                let linear = take.linear[position], masked = take.masked[position]
                data[i] = !choice.cleaned ? take.mic[position] : choice.isolated ? take.isolated[position] : linear + (masked - linear) * amount
                position = (position + 1) % Take.length
            }
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        try engine.start()
    }

    deinit { engine.stop() }
}

#if SNAPSHOT
extension AppModel {
    /// 測試時產生指定狀態的畫面。
    func pose(_ phase: Phase, canceller: Canceller?, hearing: Bool = false, discord: Bool = false,
              recording: Bool = false, take: Bool = false, playing: Playing? = nil,
              samples: Set<Sample> = [], recordingSample: Sample? = nil, person: Person = .unknown) {
        self.person = person
        self.samples = samples
        self.recordingSample = recordingSample
        self.phase = phase
        self.canceller = canceller
        self.playing = playing
        isHearingComputer = hearing
        systemAudio = hearing ? .heard : .unknown
        discordIsListening = discord
        isRecording = recording
        hasTake = take
        microphones = [.init(id: "a", name: "MacBook Air的麥克風")]
    }
}
#endif
