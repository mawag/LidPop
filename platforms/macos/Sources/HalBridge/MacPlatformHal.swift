import Foundation
import LidPopFFI

/// 组装 macOS 平台硬件抽象层，供 Rust 的 LidPopRuntime 调用
public final class MacPlatformHal: FfiPlatformHal {
    public let classic = ClassicBluetoothBridge()
    public let coreAudio = CoreAudioBridge()
    public let ioBattery = IORegistryBattery()
    public let appleControl = AppleNativeControlBridge()

    public init() {}

    public func listPairedDevices() throws -> [FfiPairedDevice] {
        classic.listPairedDevices()
    }

    public func connectClassic(address: String) throws {
        try classic.connectClassic(address: address)
    }

    public func openChannel(
        address: String,
        transport: FfiTransportKind,
        callback: FfiChannelCallback
    ) throws -> UInt64 {
        try classic.openChannel(address: address, transport: transport, callback: callback)
    }

    public func sendChannel(channelId: UInt64, data: Data) throws {
        try classic.sendChannel(channelId: channelId, data: data)
    }

    public func closeChannel(channelId: UInt64) throws {
        classic.closeChannel(channelId: channelId)
    }

    public func setDefaultAudioOutput(deviceHint: String) throws {
        try coreAudio.setDefaultAudioOutput(deviceHint: deviceHint)
    }

    public func querySystemBattery(address: String) -> FfiBatteryInfo? {
        ioBattery.queryBattery(address: address) ?? appleControl.queryNativeState(address: address)?.battery
    }

    public func supportsNativeControl(transport: FfiTransportKind) -> Bool {
        // macOS 上 bluetoothd 独占 Apple AAP L2CAP PSM 0x1001，走原生 CoreAudio / IOBluetooth 适配
        if case .l2cap(let psm) = transport, psm == 0x1001 {
            return true
        }
        return false
    }

    public func setNativeNoiseMode(address: String, mode: FfiAncMode) throws -> FfiStatePatch? {
        try appleControl.setListeningMode(address: address, mode: mode)
    }

    public func setNativeToggle(address: String, key: String, enabled: Bool) throws -> FfiStatePatch? {
        try appleControl.setToggle(address: address, key: key, enabled: enabled)
    }

    public func queryNativeState(address: String) -> FfiStatePatch? {
        appleControl.queryNativeState(address: address)
    }
}
