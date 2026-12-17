import Foundation
import IOBluetooth
import LidPopFFI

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

    public func listPairedDevices() -> [FfiPairedDevice] {
        let list = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        LidPopLogger.debug("BT", "已配对设备 \(list.count) 台，已连接 \(list.filter { $0.isConnected() }.map { $0.name ?? "?" })")
        return list.map { d in
            let ids = AppleNativeControlBridge.readDeviceIds(device: d)
            return FfiPairedDevice(
                name: d.name ?? "",
                address: (d.addressString ?? "").lowercased().replacingOccurrences(of: "-", with: ":"),
                connected: d.isConnected(),
                vendorId: ids.vendorId,
                productId: ids.productId
            )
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

    private func resolveRfcommChannel(
        device: IOBluetoothDevice,
        serviceUuid: String,
        fallback: UInt8?
    ) -> BluetoothRFCOMMChannelID? {
        let want = serviceUuid.lowercased()
        let services = (device.services as? [IOBluetoothSDPServiceRecord]) ?? []
        for s in services {
            let u = uuidString(of: s).lowercased()
            if u.contains(want) {
                var ch: BluetoothRFCOMMChannelID = 0
                if s.getRFCOMMChannelID(&ch) == kIOReturnSuccess {
                    return ch
                }
            }
        }
        return fallback
    }

    private func formatSDPUUID(_ uuid: IOBluetoothSDPUUID) -> String {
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

    private func uuidString(of record: IOBluetoothSDPServiceRecord) -> String {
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
