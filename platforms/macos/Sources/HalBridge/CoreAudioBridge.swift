import CoreAudio
import Foundation
import LidPopFFI

/// CoreAudio 路由桥接：只负责切换系统默认输出设备，严禁改动默认输入设备，
/// 否则蓝牙耳机会触发 HFP/SCO 降级成 16kHz 电话音质。
public final class CoreAudioBridge: @unchecked Sendable {
    public init() {}

    public func defaultOutputDeviceName() -> String {
        defaultDeviceID(for: kAudioHardwarePropertyDefaultOutputDevice).flatMap { deviceName($0) } ?? "未知输出"
    }

    public func defaultInputDeviceName() -> String {
        defaultDeviceID(for: kAudioHardwarePropertyDefaultInputDevice).flatMap { deviceName($0) } ?? "未知输入"
    }

    /// 获取当前系统默认输出设备的 CoreAudio DeviceUID，用于精确比对蓝牙设备 MAC
    public func defaultOutputDeviceUID() -> String? {
        defaultDeviceID(for: kAudioHardwarePropertyDefaultOutputDevice).flatMap { deviceUID($0) }
    }

    public func listOutputDeviceNames() -> [String] {
        allAudioDeviceIDs()
            .filter { hasOutputStreams($0) }
            .compactMap { deviceName($0) }
    }

    public func setDefaultAudioOutput(deviceHint: String) throws {
        let hint = deviceHint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hint.isEmpty else {
            throw FfiError.DeviceNotFound(msg: "音频输出设备提示不能为空")
        }

        let candidates = allAudioDeviceIDs().filter { hasOutputStreams($0) }
        // 1. 优先按蓝牙 MAC 匹配 DeviceUID（格式如 "02-00-00-11-22-33:output"），最稳
        let macHint = hint.uppercased().replacingOccurrences(of: ":", with: "-")
        let byUid = macHint.contains("-")
            ? candidates.first { deviceUID($0)?.uppercased().contains(macHint) == true }
            : nil
        // 2. 再按设备名精确匹配，最后子串匹配
        let exact = candidates.first { deviceName($0)?.caseInsensitiveCompare(hint) == .orderedSame }
        let fuzzy = candidates.first {
            guard let name = deviceName($0) else { return false }
            return name.localizedCaseInsensitiveContains(hint) || hint.localizedCaseInsensitiveContains(name)
        }
        let strategy = byUid != nil ? "MAC UID" : (exact != nil ? "名称精确" : "名称模糊")
        LidPopLogger.debug("AUDIO", "切换默认输出 hint=\(hint) 候选=\(candidates.count) 匹配方式=\(strategy)")
        guard var targetId = byUid ?? exact ?? fuzzy else {
            LidPopLogger.error("AUDIO", "没找到输出设备 hint=\(hint) 候选=\(candidates.compactMap { deviceName($0) })")
            throw FfiError.DeviceNotFound(msg: "CoreAudio 里没找到输出设备: \(hint)")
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
            throw FfiError.Platform(msg: "切换默认输出失败 (OSStatus \(status))")
        }
        LidPopLogger.info("AUDIO", "默认输出已切换: \(deviceName(targetId) ?? hint)")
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
