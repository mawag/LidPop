import CoreAudio
import Foundation
import LidPopFFI

/// CoreAudio 路由桥接：只负责切换系统默认输出设备，严禁改动默认输入设备，
/// 否则蓝牙耳机会触发 HFP/SCO 降级成 16kHz 电话音质。
public final class CoreAudioBridge: @unchecked Sendable {
    /// 用于跨语言稳定识别“切回系统内置扬声器”的内部提示常量
    public static let builtInSpeakerHint = "__lidpop_builtin_speaker__"

    public init() {}

    public func defaultOutputDeviceName() -> String? {
        defaultDeviceID(for: kAudioHardwarePropertyDefaultOutputDevice).flatMap { deviceName($0) }
    }

    public func defaultInputDeviceName() -> String? {
        defaultDeviceID(for: kAudioHardwarePropertyDefaultInputDevice).flatMap { deviceName($0) }
    }

    /// 获取当前系统默认输出设备的 CoreAudio DeviceUID，用于精确比对蓝牙设备 MAC
    public func defaultOutputDeviceUID() -> String? {
        defaultDeviceID(for: kAudioHardwarePropertyDefaultOutputDevice).flatMap { deviceUID($0) }
    }

    /// 获取当前系统默认输入设备的 CoreAudio DeviceUID
    public func defaultInputDeviceUID() -> String? {
        defaultDeviceID(for: kAudioHardwarePropertyDefaultInputDevice).flatMap { deviceUID($0) }
    }

    /// 一次枚举查询指定 MAC 蓝牙耳机的输出与输入活跃态，避免单次采样重复扫描 CoreAudio 设备列表
    public func audioActivity(mac: String) -> (outputRunning: Bool, inputRunning: Bool) {
        let macDash = mac.uppercased().replacingOccurrences(of: ":", with: "-")
        guard !macDash.isEmpty else { return (false, false) }
        var outputRunning = false
        var inputRunning = false
        for id in allAudioDeviceIDs() {
            guard deviceUID(id)?.uppercased().contains(macDash) == true else { continue }
            guard isDeviceRunningSomewhere(id) else { continue }
            if !outputRunning && hasOutputStreams(id) {
                outputRunning = true
            }
            if !inputRunning && hasInputStreams(id) {
                inputRunning = true
            }
            if outputRunning && inputRunning {
                break
            }
        }
        return (outputRunning, inputRunning)
    }

    /// 判断指定 MAC 蓝牙耳机的输出端点当前是否正在播放音频
    public func isAudioOutputRunning(mac: String) -> Bool {
        audioActivity(mac: mac).outputRunning
    }

    /// 判断指定 MAC 蓝牙耳机的输入端点（麦克风/HFP）当前是否正在被占用
    public func isAudioInputRunning(mac: String) -> Bool {
        audioActivity(mac: mac).inputRunning
    }

    public func listOutputDeviceNames() -> [String] {
        allAudioDeviceIDs()
            .filter { hasOutputStreams($0) }
            .compactMap { deviceName($0) }
    }

    public func setDefaultAudioOutput(deviceHint: String) throws {
        let hint = deviceHint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hint.isEmpty else {
            throw FfiError.AudioEndpointNotFound(hint: "")
        }

        let candidates = allAudioDeviceIDs().filter { hasOutputStreams($0) }
        var targetId: AudioDeviceID

        if hint == Self.builtInSpeakerHint {
            // 按 CoreAudio 传输类型与数据源识别内置扬声器，不依赖中英文设备名
            guard let builtInId = findBuiltInSpeakerDeviceID(in: candidates) else {
                LidPopLogger.error("AUDIO", "未找到系统内置扬声器候选，候选列表=\(candidates.compactMap { deviceName($0) })")
                throw FfiError.AudioEndpointNotFound(hint: hint)
            }
            LidPopLogger.debug("AUDIO", "匹配到系统内置扬声器: \(deviceName(builtInId) ?? "\(builtInId)")")
            targetId = builtInId
        } else {
            // MAC 地址提示仅按 CoreAudio DeviceUID 精确匹配，严禁回退到设备名模糊匹配
            let macHint = hint.uppercased().replacingOccurrences(of: ":", with: "-")
            let isMacAddress = macHint.range(
                of: "^([0-9A-F]{2}-){5}[0-9A-F]{2}$",
                options: .regularExpression
            ) != nil
            if isMacAddress {
                guard let matched = candidates.first(where: { deviceUID($0)?.uppercased().contains(macHint) == true }) else {
                    LidPopLogger.error("AUDIO", "按 MAC UID 未找到输出设备 hint=\(hint) 候选=\(candidates.compactMap { deviceUID($0) })")
                    throw FfiError.AudioEndpointNotFound(hint: hint)
                }
                LidPopLogger.debug("AUDIO", "切换默认输出 hint=\(hint) 匹配方式=MAC UID")
                targetId = matched
            } else {
                let exact = candidates.first { deviceName($0)?.caseInsensitiveCompare(hint) == .orderedSame }
                let fuzzy = candidates.first {
                    guard let name = deviceName($0) else { return false }
                    return name.localizedCaseInsensitiveContains(hint) || hint.localizedCaseInsensitiveContains(name)
                }
                let strategy = exact != nil ? "名称精确" : "名称模糊"
                LidPopLogger.debug("AUDIO", "切换默认输出 hint=\(hint) 候选=\(candidates.count) 匹配方式=\(strategy)")
                guard let matched = exact ?? fuzzy else {
                    LidPopLogger.error("AUDIO", "没找到输出设备 hint=\(hint) 候选=\(candidates.compactMap { deviceName($0) })")
                    throw FfiError.AudioEndpointNotFound(hint: hint)
                }
                targetId = matched
            }
        }

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            size,
            &targetId
        )
        if status != noErr {
            LidPopLogger.error("AUDIO", "切换默认输出失败 hint=\(hint) OSStatus=\(status)")
            throw FfiError.Platform(msg: "AudioObjectSetPropertyData failed (OSStatus \(status))")
        }
        LidPopLogger.info("AUDIO", "默认输出已切换: \(deviceName(targetId) ?? hint)")
    }

    /// 优先按 CoreAudio 传输类型与数据源查找内置扬声器（避免写死中英文名）
    private func findBuiltInSpeakerDeviceID(in candidates: [AudioDeviceID]) -> AudioDeviceID? {
        let builtIns = candidates.filter { transportType($0) == kAudioDeviceTransportTypeBuiltIn }
        // 1. 优先命中输出数据源为 'ispk'（Internal Speaker）的设备
        let internalSpeakerCode: UInt32 = 0x6973706B
        if let byDataSource = builtIns.first(where: { outputDataSource($0) == internalSpeakerCode }) {
            return byDataSource
        }
        // 2. 其次命中 DeviceUID 包含 BuiltInSpeaker 的设备
        if let byUid = builtIns.first(where: { deviceUID($0)?.contains("BuiltInSpeaker") == true }) {
            return byUid
        }
        // 3. 最后回退到首个内置输出设备
        return builtIns.first
    }

    private func transportType(_ id: AudioDeviceID) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(id, &addr) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private func outputDataSource(_ id: AudioDeviceID) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(id, &addr) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private func allAudioDeviceIDs() -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
        return status == noErr ? ids : []
    }

    private func hasOutputStreams(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr else {
            return false
        }
        return size > 0
    }

    private func hasInputStreams(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr else {
            return false
        }
        return size > 0
    }

    private func isDeviceRunningSomewhere(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(id, &addr) else { return false }
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &running)
        return status == noErr && running != 0
    }

    private func defaultDeviceID(for selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr else {
            return nil
        }
        return id
    }

    private func deviceName(_ id: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &name) { ptr in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, ptr)
        }
        return status == noErr ? (name as String) : nil
    }

    private func deviceUID(_ id: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &uid) { ptr in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, ptr)
        }
        return status == noErr ? (uid as String) : nil
    }
}
