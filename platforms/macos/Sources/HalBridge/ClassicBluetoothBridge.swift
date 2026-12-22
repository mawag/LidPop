import Foundation
import IOBluetooth
import LidPopFFI

/// macOS IOBluetooth 底层经典蓝牙会话状态（原始值与 CBManagerState 一致）
public enum ClassicBluetoothSessionState: Int, Equatable, Sendable {
    case unknown = 0
    case resetting = 1
    case unsupported = 2
    case unauthorized = 3
    case poweredOff = 4
    case poweredOn = 5
}

/// 通道代理：接收 IOBluetooth 异步打开、收包和关闭回调，转发给 Rust 的 FfiChannelCallback
private final class ChannelDelegate: NSObject, IOBluetoothL2CAPChannelDelegate, IOBluetoothRFCOMMChannelDelegate {
    let callback: FfiChannelCallback
    let openSemaphore = DispatchSemaphore(value: 0)
    var openStatus: IOReturn?
    var l2cap: IOBluetoothL2CAPChannel?
    var rfcomm: IOBluetoothRFCOMMChannel?
    var onChannelClosed: (() -> Void)?

    init(callback: FfiChannelCallback) {
        self.callback = callback
    }

    @objc func l2capChannelOpenComplete(_ l2capChannel: IOBluetoothL2CAPChannel!, status error: IOReturn) {
        self.l2cap = l2capChannel
        self.openStatus = error
        self.openSemaphore.signal()
    }

    @objc func l2capChannelData(_ l2capChannel: IOBluetoothL2CAPChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard dataLength > 0, let ptr = dataPointer else { return }
        let d = Data(bytes: ptr, count: dataLength)
        LidPopLogger.debug("BT RX", "L2CAP 收到 \(dataLength) 字节: \(d.map { String(format: "%02x", $0) }.joined())")
        callback.onData(data: d)
    }

    @objc func l2capChannelClosed(_ l2capChannel: IOBluetoothL2CAPChannel!) {
        LidPopLogger.debug("BT", "L2CAP 通道被对端/系统关闭")
        callback.onClosed()
        onChannelClosed?()
    }

    @objc func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        self.rfcomm = rfcommChannel
        self.openStatus = error
        self.openSemaphore.signal()
    }

    @objc func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard dataLength > 0, let ptr = dataPointer else { return }
        let d = Data(bytes: ptr, count: dataLength)
        LidPopLogger.debug("BT RX", "RFCOMM 收到 \(dataLength) 字节: \(d.map { String(format: "%02x", $0) }.joined())")
        callback.onData(data: d)
    }

    @objc func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        LidPopLogger.debug("BT", "RFCOMM 通道被对端/系统关闭")
        callback.onClosed()
        onChannelClosed?()
    }
}

private enum OpenChannelHandle {
    case l2cap(IOBluetoothL2CAPChannel)
    case rfcomm(IOBluetoothRFCOMMChannel)
}

private final class OpenChannelEntry {
    let handle: OpenChannelHandle
    let delegate: ChannelDelegate

    init(handle: OpenChannelHandle, delegate: ChannelDelegate) {
        self.handle = handle
        self.delegate = delegate
    }
}

public final class ClassicBluetoothBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var nextChannelId: UInt64 = 1
    private var channels: [UInt64: OpenChannelEntry] = [:]

    public init() {}

    /// 本机蓝牙地址（如 "02-00-00-aa-bb-cc"），用于匹配广播里的已连接主机尾号
    public func localHostAddress() -> String? {
        IOBluetoothHostController.default()?.addressAsString()
    }

    /// 只读探测 IOBluetooth 底层经典蓝牙会话状态，用于识别 bluetoothd 重启后卡死在 .unsupported 的分裂状态。
    /// 全程通过 ObjC IMP 安全调用，不依赖 KVC，避免系统私有字段变更引发异常。
    public static func classicSessionState() -> ClassicBluetoothSessionState? {
        guard let coordCls = NSClassFromString("IOBluetoothCoreBluetoothCoordinator") as? NSObject.Type else {
            return nil
        }
        let sharedSel = NSSelectorFromString("sharedInstance")
        guard coordCls.responds(to: sharedSel),
              let sharedImp = coordCls.method(for: sharedSel) else {
            return nil
        }
        typealias SharedFn = @convention(c) (AnyClass, Selector) -> Unmanaged<NSObject>?
        guard let coord = unsafeBitCast(sharedImp, to: SharedFn.self)(coordCls, sharedSel)?.takeUnretainedValue() else {
            return nil
        }

        let cmSel = NSSelectorFromString("classicManager")
        guard coord.responds(to: cmSel),
              let cmImp = coord.method(for: cmSel) else {
            return nil
        }
        typealias ObjFn = @convention(c) (NSObject, Selector) -> Unmanaged<NSObject>?
        guard let classicMgr = unsafeBitCast(cmImp, to: ObjFn.self)(coord, cmSel)?.takeUnretainedValue() else {
            return nil
        }

        let stateSel = NSSelectorFromString("state")
        guard classicMgr.responds(to: stateSel),
              let stateImp = classicMgr.method(for: stateSel) else {
            return nil
        }
        typealias StateFn = @convention(c) (NSObject, Selector) -> Int
        let raw = unsafeBitCast(stateImp, to: StateFn.self)(classicMgr, stateSel)
        return ClassicBluetoothSessionState(rawValue: raw)
    }

    /// 优先读取 macOS 蓝牙显示别名（`getDisplayName`）：AirPods 在已连接状态下 `device.name` 会回退为固件默认名 "AirPods"，
    /// 而用户在系统设置中命名的名称保存在 `getDisplayName`；未设别名的设备该字段为空时再回退到 `device.name`。
    public static func displayName(of device: IOBluetoothDevice) -> String {
        let sel = NSSelectorFromString("getDisplayName")
        if device.responds(to: sel), let imp = device.method(for: sel) {
            typealias Fn = @convention(c) (NSObject, Selector) -> Unmanaged<NSString>?
            if let raw = unsafeBitCast(imp, to: Fn.self)(device, sel) {
                let trimmed = (raw.takeUnretainedValue() as String)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return device.name ?? ""
    }

    public func listPairedDevices() -> [FfiPairedDevice] {
        let all = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        let list = all.filter(Self.isHeadphoneDevice)
        LidPopLogger.debug(
            "BT",
            "已配对蓝牙设备 \(all.count) 台，过滤后耳机 \(list.count) 台，已连接 \(list.filter { $0.isConnected() }.map { Self.displayName(of: $0) })"
        )
        return list.map { d in
            let ids = AppleNativeControlBridge.readDeviceIds(device: d)
            return FfiPairedDevice(
                name: Self.displayName(of: d),
                address: (d.addressString ?? "").lowercased().replacingOccurrences(of: "-", with: ":"),
                connected: d.isConnected(),
                vendorId: ids.vendorId,
                productId: ids.productId,
                sdpUuids: Self.cachedSdpUuids(of: d)
            )
        }
    }

    /// 只读读取系统缓存的经典蓝牙 SDP 服务 UUID（归一化为小写字符串，不触发空口查询）
    public static func cachedSdpUuids(of device: IOBluetoothDevice) -> [String] {
        let services = (device.services as? [IOBluetoothSDPServiceRecord]) ?? []
        var seen: Set<String> = []
        var result: [String] = []
        for record in services {
            let raw = uuidString(of: record).lowercased()
            for part in raw.split(separator: ",") {
                let token = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if !token.isEmpty && seen.insert(token).inserted {
                    result.append(token)
                }
            }
        }
        return result
    }

    /// 判定已配对蓝牙设备是否为耳机（严禁依赖设备名称关键词）。
    /// 优先级：蓝牙标准 CoD -> Apple/Beats 耳机 Product ID -> 明确非耳机 CoD 排除 -> 缓存 SDP 服务 UUID。
    public static func isHeadphoneDevice(_ device: IOBluetoothDevice) -> Bool {
        let majorAudio = BluetoothDeviceClassMajor(kBluetoothDeviceClassMajorAudio)
        let headphoneMinors: [BluetoothDeviceClassMinor] = [
            BluetoothDeviceClassMinor(kBluetoothDeviceClassMinorAudioHeadset),
            BluetoothDeviceClassMinor(kBluetoothDeviceClassMinorAudioHandsFree),
            BluetoothDeviceClassMinor(kBluetoothDeviceClassMinorAudioHeadphones),
        ]
        // 1. 蓝牙标准 Class of Device：Audio 大类且小类为耳机 / 免提 / 头戴耳机
        if device.deviceClassMajor == majorAudio && headphoneMinors.contains(device.deviceClassMinor) {
            return true
        }

        // 2. Apple/Beats 耳机 Product ID 区间为 0x20xx（兜住 iCloud 同步后 CoD 为 0 的耳机，并排除 Magic 键鼠与 Watch）
        let ids = AppleNativeControlBridge.readDeviceIds(device: device)
        if ids.vendorId == 0x004C, let pid = ids.productId, (pid >> 8) == 0x20 {
            return true
        }

        // 3. CoD 明确标明不是音频大类，或属于音箱/麦克风/车载/HiFi 等非耳机音频小类，直接排除
        let unclassifiedAudio = BluetoothDeviceClassMinor(kBluetoothDeviceClassMinorAudioUnclassified)
        if device.classOfDevice != 0 {
            if device.deviceClassMajor != majorAudio || device.deviceClassMinor != unclassifiedAudio {
                return false
            }
        }

        // 4. CoD 为 0 或音频未分类时，仅信任已缓存的耳机/协议 SDP 服务 UUID
        return hasHeadphoneSdpProfile(device)
    }

    /// 仅检查系统已缓存的 SDP 记录是否含 Headset/Hands-Free 或小米 RCSP/小爱 SPP 服务 UUID
    private static func hasHeadphoneSdpProfile(_ device: IOBluetoothDevice) -> Bool {
        cachedSdpUuids(of: device).contains { u in
            u.contains("0x1108")
                || u.contains("0x111e")
                || u.contains("0000fd2d-")
                || u == "0xfd2d"
                || u.contains("00001101-0000-1000-8000-008584d01810")
                || u.contains("df21fe2c")
        }
    }

    public func connectClassic(address: String) throws {
        guard let device = findDevice(byAddress: address) else {
            throw FfiError.DeviceNotPaired(name: address)
        }
        if device.isConnected() {
            LidPopLogger.debug("BT", "设备已连接，跳过 openConnection: \(address)")
            return
        }
        LidPopLogger.info("BT", "发起经典蓝牙连接: \(address)")
        let r = device.openConnection()
        if r != kIOReturnSuccess {
            // 连接超时/报错返回瞬间，系统可能已完成链路建立，复查避免误报失败
            if device.isConnected() {
                LidPopLogger.info("BT", "openConnection 返回 0x\(String(UInt32(bitPattern: r), radix: 16))，但设备已连接，按成功处理: \(address)")
                return
            }
            if r == kIOReturnTimeout {
                LidPopLogger.error("BT", "经典蓝牙连接超时 kIOReturnTimeout (0xe00002d6): \(address)（耳机可能未就绪或正被其他设备占用）")
                throw FfiError.ConnectTimeout(address: address)
            }
            throw FfiError.Platform(msg: "IOBluetooth openConnection failed: 0x\(String(UInt32(bitPattern: r), radix: 16))")
        }
    }

    public func openChannel(
        address: String,
        transport: FfiTransportKind,
        callback: FfiChannelCallback
    ) throws -> UInt64 {
        // 必须在后台线程等待 RunLoop 回调，防止主线程调用时自己把自己卡死
        if Thread.isMainThread {
            throw FfiError.Platform(msg: "openChannel must be called on a background thread")
        }
        guard let device = findDevice(byAddress: address) else {
            throw FfiError.DeviceNotPaired(name: address)
        }
        if !device.isConnected() {
            let r = device.openConnection()
            if r != kIOReturnSuccess {
                throw FfiError.ChannelOpenFailed(msg: "openConnection failed: 0x\(String(UInt32(bitPattern: r), radix: 16))")
            }
        }

        let delegate = ChannelDelegate(callback: callback)
        var initResult: IOReturn = kIOReturnError
        var rawL2cap: IOBluetoothL2CAPChannel?
        var rawRfcomm: IOBluetoothRFCOMMChannel?
        var isL2cap = false

        switch transport {
        case .l2cap(let psm):
            isL2cap = true
            LidPopLogger.debug("BT", "打开 L2CAP: addr=\(address) psm=0x\(String(psm, radix: 16))")
            DispatchQueue.main.sync {
                initResult = device.openL2CAPChannelAsync(&rawL2cap, withPSM: psm, delegate: delegate)
                if let ch = rawL2cap {
                    // 官方要求：显式 setDelegate 注册数据监听后打开流程才会完成
                    _ = ch.setDelegate(delegate)
                }
            }
        case .rfcomm(let serviceUuid, let fallbackChannel):
            isL2cap = false
            guard let chId = resolveRfcommChannel(device: device, serviceUuid: serviceUuid, fallback: fallbackChannel) else {
                LidPopLogger.error("BT", "RFCOMM 未找到通道: addr=\(address) uuid=\(serviceUuid)")
                throw FfiError.ChannelOpenFailed(msg: "No RFCOMM channel matched in SDP and no fallback configured")
            }
            LidPopLogger.debug("BT", "打开 RFCOMM: addr=\(address) ch=\(chId) uuid=\(serviceUuid)")
            DispatchQueue.main.sync {
                initResult = device.openRFCOMMChannelAsync(&rawRfcomm, withChannelID: chId, delegate: delegate)
                if let ch = rawRfcomm {
                    _ = ch.setDelegate(delegate)
                }
            }
        case .none, .bleGatt:
            throw FfiError.Unsupported(msg: "Transport does not use classic Bluetooth channels")
        }

        if initResult != kIOReturnSuccess {
            LidPopLogger.error("BT", "异步打开直接返回失败: 0x\(String(UInt32(bitPattern: initResult), radix: 16))")
            throw FfiError.ChannelOpenFailed(msg: "Async channel open failed: 0x\(String(UInt32(bitPattern: initResult), radix: 16))")
        }

        // 最长等 5 秒 openComplete（和 Phase 0 实测一致）
        let waitRes = delegate.openSemaphore.wait(timeout: .now() + 5.0)
        if waitRes == .timedOut {
            LidPopLogger.error("BT", "等待 openComplete 超时（5s）: addr=\(address) isL2cap=\(isL2cap)")
            throw FfiError.ChannelTimeoutBusy(isL2cap: isL2cap)
        }
        guard delegate.openStatus == kIOReturnSuccess else {
            let code = delegate.openStatus ?? kIOReturnError
            LidPopLogger.error("BT", "openComplete 失败: 0x\(String(UInt32(bitPattern: code), radix: 16))")
            throw FfiError.ChannelOpenFailed(msg: "Channel open failed: 0x\(String(UInt32(bitPattern: code), radix: 16))")
        }
        LidPopLogger.debug("BT", "通道打开成功: addr=\(address)")

        let handle: OpenChannelHandle
        if isL2cap, let ch = delegate.l2cap ?? rawL2cap {
            handle = .l2cap(ch)
        } else if !isL2cap, let ch = delegate.rfcomm ?? rawRfcomm {
            handle = .rfcomm(ch)
        } else {
            throw FfiError.ChannelOpenFailed(msg: "Channel handle is nil")
        }

        lock.lock()
        let id = nextChannelId
        nextChannelId += 1
        let entry = OpenChannelEntry(handle: handle, delegate: delegate)
        delegate.onChannelClosed = { [weak self] in
            self?.lock.lock()
            self?.channels.removeValue(forKey: id)
            self?.lock.unlock()
        }
        channels[id] = entry
        lock.unlock()
        return id
    }

    public func sendChannel(channelId: UInt64, data: Data) throws {
        lock.lock()
        let entry = channels[channelId]
        lock.unlock()
        guard let entry else {
            throw FfiError.Platform(msg: "Channel closed or missing: \(channelId)")
        }
        LidPopLogger.debug("BT TX", "chId=\(channelId) 发送 \(data.count) 字节: \(data.map { String(format: "%02x", $0) }.joined())")
        var bytes = [UInt8](data)
        let r: IOReturn = bytes.withUnsafeMutableBytes { buf in
            guard let ptr = buf.baseAddress else { return kIOReturnBadArgument }
            switch entry.handle {
            case .l2cap(let ch):
                return ch.writeSync(ptr, length: UInt16(buf.count))
            case .rfcomm(let ch):
                return ch.writeSync(ptr, length: UInt16(buf.count))
            }
        }
        if r != kIOReturnSuccess {
            throw FfiError.Platform(msg: "Channel write failed: 0x\(String(UInt32(bitPattern: r), radix: 16))")
        }
    }

    public func closeChannel(channelId: UInt64) {
        lock.lock()
        let entry = channels.removeValue(forKey: channelId)
        lock.unlock()
        guard let entry else { return }
        LidPopLogger.debug("BT", "主动关闭通道 chId=\(channelId)")
        switch entry.handle {
        case .l2cap(let ch): _ = ch.close()
        case .rfcomm(let ch): _ = ch.close()
        }
    }

    private func findDevice(byAddress addr: String) -> IOBluetoothDevice? {
        let want = addr.lowercased().replacingOccurrences(of: "-", with: ":")
        let list = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        return list.first {
            ($0.addressString ?? "").lowercased().replacingOccurrences(of: "-", with: ":") == want
        }
    }

    private static func sdpUuidMatches(_ recordUuids: String, target: String) -> Bool {
        let want = target.lowercased()
        let basePrefix = "0000"
        let baseSuffix = "-0000-1000-8000-00805f9b34fb"
        let shortHex: String?
        if want.hasPrefix(basePrefix), want.hasSuffix(baseSuffix), want.count == 36 {
            let start = want.index(want.startIndex, offsetBy: 4)
            let end = want.index(want.startIndex, offsetBy: 8)
            shortHex = "0x" + want[start..<end]
        } else {
            shortHex = nil
        }
        return recordUuids.split(separator: ",").contains { raw in
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if token.isEmpty { return false }
            if token == want { return true }
            if let shortHex, token == shortHex { return true }
            return false
        }
    }

    private func resolveRfcommChannel(
        device: IOBluetoothDevice,
        serviceUuid: String,
        fallback: UInt8?
    ) -> BluetoothRFCOMMChannelID? {
        let services = (device.services as? [IOBluetoothSDPServiceRecord]) ?? []
        let primary = serviceUuid.lowercased()
        let targets: [String]
        if primary == "0000fd2d-0000-1000-8000-00805f9b34fb" {
            // 小米控制通道三级 SDP 回退链：MIUI SPP -> 小爱 SPP -> 标准 SPP
            targets = [
                "0000fd2d-0000-1000-8000-00805f9b34fb",
                "00001101-0000-1000-8000-008584d01810",
                "00001101-0000-1000-8000-00805f9b34fb",
            ]
        } else {
            targets = [primary]
        }
        for target in targets {
            for s in services {
                let u = Self.uuidString(of: s)
                if Self.sdpUuidMatches(u, target: target) {
                    var ch: BluetoothRFCOMMChannelID = 0
                    if s.getRFCOMMChannelID(&ch) == kIOReturnSuccess {
                        LidPopLogger.debug("BT", "SDP 命中 RFCOMM 通道: target=\(target) ch=\(ch)")
                        return ch
                    }
                }
            }
        }
        if let fallback {
            LidPopLogger.debug("BT", "SDP 未命中 \(targets)，回退默认 RFCOMM 通道 ch=\(fallback)")
        }
        return fallback
    }

    private static func formatSDPUUID(_ uuid: IOBluetoothSDPUUID) -> String {
        let d = Data(referencing: uuid)
        let hex = d.map { String(format: "%02x", $0) }.joined()
        switch d.count {
        case 2, 4:
            return "0x" + hex.uppercased()
        case 16:
            let c = Array(hex)
            func seg(_ a: Int, _ b: Int) -> String { String(c[a..<b]) }
            return [seg(0, 8), seg(8, 12), seg(12, 16), seg(16, 20), seg(20, 32)].joined(separator: "-")
        default:
            return hex
        }
    }

    private static func uuidString(of record: IOBluetoothSDPServiceRecord) -> String {
        guard let attr = record.getAttributeDataElement(0x0001) else { return "" }
        var parts: [String] = []
        if let u = attr.getUUIDValue() { parts.append(formatSDPUUID(u)) }
        if let arr = attr.getArrayValue() {
            for item in arr {
                if let e = item as? IOBluetoothSDPDataElement, let u = e.getUUIDValue() {
                    parts.append(formatSDPUUID(u))
                } else if let u = item as? IOBluetoothSDPUUID {
                    parts.append(formatSDPUUID(u))
                }
            }
        }
        return parts.joined(separator: ",")
    }
}
