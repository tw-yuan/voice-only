import CoreAudio
import Foundation

func check(_ status: OSStatus, _ action: String) throws {
    if status != noErr { throw Problem("\(action)失敗（\(status)）") }
}

enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let blackHole = "BlackHole2ch_UID"
    static let discord = "com.hnc.Discord"

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func value<Value>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: Value) throws -> Value {
        var address = address(selector), value = initial, size = UInt32(MemoryLayout<Value>.size)
        try check(withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }, "讀取音訊裝置")
        return value
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        let none: Unmanaged<CFString>? = nil
        return (try? value(object, selector, none))??.takeRetainedValue() as String?
    }

    static func list(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                     _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var address = address(selector, scope), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    static func find<Key>(_ selector: AudioObjectPropertySelector, _ key: Key) -> AudioObjectID? {
        var address = address(selector), key = key
        var found = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &key) {
            AudioObjectGetPropertyData(system, &address, UInt32(MemoryLayout<Key>.size), $0, &size, &found)
        }
        return status == noErr && found != kAudioObjectUnknown ? found : nil
    }

    static func device(_ uid: String) -> AudioObjectID? { find(kAudioHardwarePropertyTranslateUIDToDevice, uid as CFString) }

    /// Discord 是否正在從 BlackHole 收音。只有在語音頻道裡才會是 true。
    static func discordIsListening() -> Bool {
        guard let blackHole = device(blackHole) else { return false }
        return list(system, kAudioHardwarePropertyProcessObjectList).contains { process in
            string(process, kAudioProcessPropertyBundleID)?.hasPrefix(discord) == true
                && (try? value(process, kAudioProcessPropertyIsRunningInput, UInt32(0))) == 1
                && list(process, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput).contains(blackHole)
        }
    }

    /// 用系統預設麥克風；預設是虛擬裝置（例如 BlackHole）時改用內建麥克風。
    static func defaultMicrophone() throws -> String {
        if let device = try? value(system, kAudioHardwarePropertyDefaultInputDevice, AudioObjectID(kAudioObjectUnknown)),
           device != kAudioObjectUnknown,
           (try? value(device, kAudioDevicePropertyTransportType, UInt32(0))) != kAudioDeviceTransportTypeVirtual,
           let uid = string(device, kAudioDevicePropertyDeviceUID) { return uid }
        let builtIn = "BuiltInMicrophoneDevice"
        guard device(builtIn) != nil else { throw Problem("找不到麥克風") }
        return builtIn
    }
}

/// 麥克風、系統音訊、BlackHole 綁成同一個聚合裝置，由 Core Audio 對齊時脈。
final class Route {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var callback: AudioDeviceIOProcID?

    init(microphone: String, canceller: Canceller) throws {
        do { try open(microphone, canceller) } catch { close(); throw error }
    }

    deinit { close() }

    private func open(_ microphone: String, _ canceller: Canceller) throws {
        // 排除自己，否則送出去的人聲會被當成喇叭聲消掉
        guard let me = HAL.find(kAudioHardwarePropertyTranslatePIDToProcessObject, getpid())
        else { throw Problem("辨識本程式的音訊失敗") }
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
        description.isPrivate = true
        try check(AudioHardwareCreateProcessTap(description, &tap), "擷取系統音訊")

        let setup: [String: Any] = [
            kAudioAggregateDeviceNameKey: "只留人聲",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: microphone,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: microphone],
                // 必須是數字 1，傳 true 會被 Core Audio 忽略
                [kAudioSubDeviceUIDKey: HAL.blackHole, kAudioSubDeviceDriftCompensationKey: 1],
            ],
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: 1],
            ],
        ]
        try check(AudioHardwareCreateAggregateDevice(setup as CFDictionary, &device), "建立音訊裝置")

        var address = HAL.address(kAudioDevicePropertyNominalSampleRate), rate = 48000.0
        guard AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Double>.size), &rate) == noErr
        else { throw Problem("這支麥克風不支援 48 kHz") }

        try check(AudioDeviceCreateIOProcIDWithBlock(&callback, device, nil) { _, input, _, output, _ in
            let sources = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let sinks = UnsafeMutableAudioBufferListPointer(output)
            // 輸入依序為：麥克風、BlackHole、系統音訊
            guard sources.count >= 2, let micData = sources[0].mData?.assumingMemoryBound(to: Float.self),
                  let refData = sources[sources.count - 1].mData?.assumingMemoryBound(to: Float.self),
                  let sink = sinks.last, let outData = sink.mData?.assumingMemoryBound(to: Float.self) else { return }
            let micStep = Int(sources[0].mNumberChannels), refStep = Int(sources[sources.count - 1].mNumberChannels)
            let outStep = Int(sink.mNumberChannels)
            for i in 0..<Int(sink.mDataByteSize) / (MemoryLayout<Float>.size * outStep) {
                var mic: Float = 0, ref: Float = 0
                for c in 0..<micStep { mic += micData[i * micStep + c] }
                for c in 0..<refStep { ref += refData[i * refStep + c] }
                let voice = canceller.exchange(mic: mic / Float(micStep), ref: ref / Float(refStep))
                for c in 0..<outStep { outData[i * outStep + c] = voice }
            }
        }, "建立音訊處理")
        try check(AudioDeviceStart(device, callback), "啟動音訊")
    }

    private func close() {
        if device != kAudioObjectUnknown {
            if let callback {
                AudioDeviceStop(device, callback)
                AudioDeviceDestroyIOProcID(device, callback)
            }
            AudioHardwareDestroyAggregateDevice(device)
        }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
    }
}
