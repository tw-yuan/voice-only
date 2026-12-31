import SwiftUI

extension Color {
    /// 喇叭聲，也就是被去掉的部分。
    static let removed = Color(red: 1, green: 0.42, blue: 0.27)
    static let stage = Color(red: 0.114, green: 0.071, blue: 0.086)
    static let voice = Color.white
}

/// 後層是麥克風收到的，前層是送給 Discord 的；露出來的橘色就是被去掉的聲音。
struct Bars: View {
    /// 由新到舊，第 index 條的音量。
    let level: (_ index: Int, _ count: Int) -> (mic: Float, sent: Float)

    var body: some View {
        Canvas { context, size in
            let step: CGFloat = 7, count = Int(size.width / step)
            for i in 0..<count {
                let (mic, sent) = level(i, count)
                let x = size.width - CGFloat(i + 1) * step
                for (level, color) in [(mic, Color.removed), (sent, Color.voice)] {
                    let height = max(4, Self.height(level) * size.height)
                    let bar = CGRect(x: x, y: (size.height - height) / 2, width: 4, height: height)
                    context.fill(Path(roundedRect: bar, cornerRadius: 2), with: .color(color))
                }
            }
        }
        .accessibilityHidden(true)
    }

    /// -60 dB 為 0，0 dB 為 1。
    static func height(_ rms: Float) -> CGFloat { CGFloat(max(0, min(1, 1 + 20 * log10(rms + 1e-9) / 60))) }
}

struct Wave: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 1 : 1 / 20, paused: !model.isRunning)) { _ in
            let levels = model.canceller?.levels, hops = 3
            let newest = (levels?.count ?? 0) / hops
            Bars { index, _ in
                (0..<hops).reduce(into: (mic: Float(0), sent: Float(0))) { peak, h in
                    let level = levels?.at((newest - 1 - index) * hops + h) ?? (mic: 0, sent: 0)
                    peak = (max(peak.mic, level.mic), max(peak.sent, level.sent))
                }
            }
        }
    }
}

/// 試聽錄音的波形，跟著力道改變。
struct TakeWave: View {
    let take: Take
    let strength: Float
    let isolated: Bool

    var body: some View {
        Bars { index, count in
            let length = Take.length / count, start = (count - 1 - index) * length
            var mic: Float = 0, sent: Float = 0
            for i in start..<start + length {
                let voice = isolated ? take.isolated[i] : take.linear[i] + (take.masked[i] - take.linear[i]) * strength
                mic += take.mic[i] * take.mic[i]
                sent += voice * voice
            }
            return ((mic / Float(length)).squareRoot(), (sent / Float(length)).squareRoot())
        }
    }
}

/// 每一頁上半部的深色舞台：一句話加一張波形。
struct Stage<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 28, weight: .bold)).foregroundStyle(Color.voice)
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(24)
        .background(Color.stage)
    }
}

struct Strength: View {
    @Bindable var model: AppModel

    var body: some View {
        Slider(value: $model.strength, in: 0...1) { Text("力道") } minimumValueLabel: { Text("自然") } maximumValueLabel: { Text("乾淨") }
    }
}

/// 還沒錄過聲音時，改成帶去錄樣本。
struct IsolateToggle: View {
    @Bindable var model: AppModel
    var font = Font.body

    var body: some View {
        HStack {
            Text("只留我的聲音").font(font).frame(maxWidth: .infinity, alignment: .leading)
            switch model.person {
            case .known: Toggle("只留我的聲音", isOn: $model.isolates).toggleStyle(.switch).labelsHidden()
            case .learning: ProgressView().controlSize(.small).accessibilityLabel("正在記住你的聲音")
            case .unknown, .failed: Button("錄聲音樣本") { model.tab = .voice }
            }
        }
    }
}

struct MicrophonePicker: View {
    @Bindable var model: AppModel

    var body: some View {
        Picker("麥克風", selection: $model.microphone) {
            Text("系統預設").tag("")
            ForEach(model.microphones) { Text($0.name).tag($0.id) }
        }
    }
}

// MARK: - 選單列面板

struct Panel: View {
    @Bindable var model: AppModel
    let openWindow: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Wave(model: model)
                .frame(height: 72)
                .padding(16)
                .background(Color.stage)
            VStack(alignment: .leading, spacing: 16) {
                Text(model.headline).font(.headline)
                Toggle(isOn: $model.enabled) { Text("去除喇叭聲").frame(maxWidth: .infinity, alignment: .leading) }
                    .toggleStyle(.switch)
                    .disabled(!model.isRunning)
                Strength(model: model).disabled(!model.enabled)
                if model.person == .known { IsolateToggle(model: model) }
                HStack {
                    Button(model.isRunning ? "打開視窗" : "檢查設定", action: openWindow)
                    Spacer()
                    Button("結束") { NSApp.terminate(nil) }
                }
            }
            .padding(16)
        }
        .frame(width: 320)
    }
}

// MARK: - 主視窗

struct MainWindow: View {
    @Bindable var model: AppModel

    var body: some View {
        if model.setupDone && (model.isRunning || model.phase == .starting || model.tab == .settings) {
            VStack(spacing: 0) {
                Picker("頁面", selection: $model.tab) { ForEach(AppModel.Tab.allCases, id: \.self) { Text($0.rawValue) } }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .padding(12)
                switch model.tab {
                case .live: Live(model: model)
                case .voice: Voice(model: model)
                case .listen: Listen(model: model)
                case .settings: Preferences(model: model)
                }
            }
            .frame(width: 520, height: 520)
        } else {
            Setup(model: model).frame(width: 520, height: 520)
        }
    }
}

struct Live: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            Stage(title: model.headline) {
                Wave(model: model)
                HStack {
                    Text("麥克風").foregroundStyle(Color.removed)
                    Spacer()
                    Text(model.discordIsListening ? "Discord 收音中" : "Discord 未收音").foregroundStyle(Color.voice)
                }
                .font(.callout.weight(.medium))
            }
            VStack(alignment: .leading, spacing: 20) {
                Toggle(isOn: $model.enabled) { Text("去除喇叭聲").font(.title3.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading) }
                    .toggleStyle(.switch)
                    .controlSize(.large)
                Strength(model: model).disabled(!model.enabled)
                IsolateToggle(model: model, font: .title3.weight(.semibold)).controlSize(.large)
                MicrophonePicker(model: model)
            }
            .padding(24)
        }
    }
}

struct Voice: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            Stage(title: model.recordingSample?.name ?? model.personHeadline) {
                if let sample = model.recordingSample {
                    Text(sample.prompt)
                        .font(.title3)
                        .lineSpacing(6)
                        .foregroundStyle(Color.voice)
                        .frame(maxHeight: .infinity, alignment: .topLeading)
                    TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                        ProgressView(value: model.canceller?.sampler.progress ?? 0).tint(.removed)
                    }
                } else {
                    Wave(model: model)
                }
            }
            VStack(spacing: 0) {
                ForEach(Sample.allCases) { sample in
                    row(sample)
                    if sample != Sample.allCases.last { Divider() }
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 8)
        }
        .onDisappear {
            model.stopPlaying()
            model.cancelSample()
        }
    }

    private func row(_ sample: Sample) -> some View {
        let isDone = model.samples.contains(sample), isRecording = model.recordingSample == sample
        return HStack(spacing: 12) {
            Image(systemName: isDone ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(isDone ? Color.green : Color.secondary)
                .accessibilityLabel(isDone ? "已錄" : "未錄")
            Text(sample.name).font(.title3)
            Spacer()
            if isDone, !isRecording {
                Button { model.play(sample) } label: { Image(systemName: model.playingSample == sample ? "stop.fill" : "play.fill") }
                    .accessibilityLabel(model.playingSample == sample ? "停止播放\(sample.name)" : "播放\(sample.name)")
            }
            Button(isRecording ? "取消" : isDone ? "重錄" : "錄 \(sample.seconds) 秒") {
                if isRecording { model.cancelSample() } else { model.record(sample) }
            }
            .disabled(!model.isRunning || (model.recordingSample != nil && !isRecording))
        }
        .frame(height: 56)
    }
}

struct Listen: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            Stage(title: model.hasTake ? "消除前後" : model.isRecording ? "錄音中" : "邊放音樂邊說話") {
                if model.hasTake, let take = model.canceller?.take {
                    TakeWave(take: take, strength: AppModel.maskAmount(model.strength),
                             isolated: model.isolates && model.person == .known)
                } else {
                    Wave(model: model)
                }
            }
            VStack(spacing: 20) {
                if model.hasTake {
                    HStack(spacing: 12) {
                        version("消除前", .before)
                        version("消除後", .after)
                    }
                    if model.person == .known { IsolateToggle(model: model) }
                    HStack(spacing: 20) {
                        Strength(model: model).disabled(model.isolates && model.person == .known)
                        Button("重錄", action: model.record)
                    }
                } else if model.isRecording {
                    TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                        ProgressView(value: model.canceller?.take.progress ?? 0).tint(.removed)
                    }
                } else {
                    Button(action: model.record) { Label("錄 10 秒", systemImage: "record.circle").padding(.horizontal, 12) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(!model.isRunning)
                }
            }
            .frame(height: 148)
            .padding(24)
        }
        .onDisappear(perform: model.stopPlaying)
    }

    private func version(_ name: String, _ version: AppModel.Playing) -> some View {
        let isPlaying = model.playing == version
        return Button { model.play(version) } label: {
            Label(name, systemImage: isPlaying ? "stop.fill" : "play.fill")
                .font(.title3.weight(.semibold))
                .frame(maxWidth: .infinity)
                .frame(height: 56)
                .foregroundStyle(version == .before ? Color.stage : Color.voice)
                .background(version == .before ? Color.removed : Color.stage, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.15)))
                .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPlaying ? "停止播放\(name)" : "播放\(name)")
    }
}

struct Preferences: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            Section {
                MicrophonePicker(model: model)
                Toggle("登入時啟動", isOn: $model.launchAtLogin)
            }
            Section {
                LabeledContent("聲音樣本") {
                    Button("全部刪除", role: .destructive) { model.isDeletingSamples = true }
                        .disabled(model.samples.isEmpty)
                        .confirmationDialog("刪除所有聲音樣本？", isPresented: $model.isDeletingSamples) {
                            Button("刪除", role: .destructive, action: model.deleteSamples)
                        }
                }
            }
            Section {
                LabeledContent("麥克風權限") { Button("系統設定") { model.open(.microphone) } }
                LabeledContent("系統音訊權限") { Button("系統設定") { model.open(.systemAudio) } }
                LabeledContent("連接 Discord") { Button("重新檢查") { model.setupDone = false; model.tab = .live } }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 首次設定與排除問題

struct Setup: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("連接 Discord")
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(Color.voice)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
                .background(Color.stage)
            VStack(spacing: 0) {
                step("麥克風", done: model.phase != .noPermission && model.phase != .starting) {
                    Button("允許") { model.open(.microphone) }
                }
                Divider()
                step("BlackHole 2ch", done: model.hasBlackHole) {
                    if model.phase == .noBlackHole { Button("下載") { model.open(.blackHole) } }
                }
                Divider()
                step("系統音訊", done: model.systemAudio == .heard) {
                    if model.systemAudio == .blocked { Button("允許") { model.open(.systemAudio) } }
                    Button("播一聲測試") { Task { await model.testSystemAudio() } }
                        .disabled(!model.isRunning || model.systemAudio == .testing)
                }
                Divider()
                step("Discord 輸入裝置選 BlackHole 2ch", done: model.discordIsListening) {
                    Button("打開 Discord", action: model.openDiscord)
                }
            }
            .padding(.horizontal, 24)
            Spacer()
            if case .failed(let reason) = model.phase {
                VStack(alignment: .leading, spacing: 12) {
                    Text(reason).foregroundStyle(.red)
                    MicrophonePicker(model: model)
                }
                .padding(.horizontal, 24)
            }
            HStack {
                Spacer()
                Button("完成") { model.setupDone = true }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.isRunning)
            }
            .padding(24)
        }
    }

    private func step(_ name: String, done: Bool, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .font(.title2)
                .foregroundStyle(done ? Color.green : Color.secondary)
                .accessibilityLabel(done ? "已完成" : "未完成")
            Text(name).font(.title3)
            Spacer()
            if !done { action() }
        }
        .frame(height: 64)
    }
}
