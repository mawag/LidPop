import CoreAudio
import Foundation
import IOBluetooth
import ObjectiveC
import LidPopFFI

/// macOS 原生 Apple/Beats 控制适配层（PAL）。
///
/// 实证结论（BeatsBar + 本机 macOS 27.2.1 日志）：
/// 1. macOS 的 IOBluetooth.framework / AMFI 阻断了用户态直接打开 L2CAP PSM 0x1001；
/// 2. IOBluetoothDevice.setListeningMode: 仅修改进程内本地字段，不会下发给耳机硬件；
/// 3. Beats/AirPods 会在 CoreAudio 同时注册 :input 与 :output 端点，必须扫描全部匹配端点及其 Control/Stream 对象。
public final class AppleNativeControlBridge: @unchecked Sendable {
    /// Apple 原生电量读取元信息：明确区分 IOPS 与 IOBluetooth 来源，并透传充电位是否权威
    public struct NativeBatteryMeta: Equatable, Sendable {
        public let source: FfiBatterySource
        public let chargingAuthoritative: Bool

        public init(source: FfiBatterySource, chargingAuthoritative: Bool) {
            self.source = source
            self.chargingAuthoritative = chargingAuthoritative
        }
    }

    private static let selectorLSTM: AudioObjectPropertySelector = 0x6C73746D // 'lstm'
    private static let selectorLSMS: AudioObjectPropertySelector = 0x6C736D73 // 'lsms'

    private struct AudioCandidate {
        let id: AudioDeviceID
        let uid: String
        let name: String
        let hasOutput: Bool
    }

    private struct LstmTarget {
        let objectID: AudioObjectID
        let label: String
        let scope: AudioObjectPropertyScope
        let scopeName: String
        let size: UInt32
        let settable: Bool
        let currentByte: UInt8?
        let rawHex: String
    }

    private struct LstmListenerEntry {
        let address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
        let mac: String
        let readScope: AudioObjectPropertyScope
        let label: String
    }

    private static let macRegex = try? NSRegularExpression(
        pattern: "([0-9A-Fa-f]{2}[-:]){5}[0-9A-Fa-f]{2}"
    )

    private let monitorQueue = DispatchQueue(label: "lidpop.apple-lstm-monitor", qos: .utility)
    private var isMonitoring: Bool = false
    private var onListeningModeChanged: (@Sendable (_ address: String, _ mode: FfiAncMode) -> Void)?
    private var deviceListListenerAddress: AudioObjectPropertyAddress?
    private var deviceListListenerBlock: AudioObjectPropertyListenerBlock?
    private var lstmListeners: [AudioObjectID: LstmListenerEntry] = [:]
    private let batteryMetaLock = NSLock()
    private var lastBatteryMetaByMac: [String: NativeBatteryMeta] = [:]

    public init() {}

    deinit {
        // 注销时同步清理（若外部未显式 stop）
        if isMonitoring {
            monitorQueue.sync {
                removeAllListenersLocked()
            }
        }
    }

    /// 判断系统已配对设备是否为 Apple / Beats 设备（支持蓝牙芯片厂商与系统私有标记）
    internal static func isAppleDevice(_ device: IOBluetoothDevice) -> Bool {
        if callBool(device, "isAppleDevice") == true {
            return true
        }
        return readDeviceIds(device: device).vendorId == 0x004C
    }

    /// 读取系统已配对设备的 Vendor ID 与 Product ID（用于精确识别 Apple 0x004C 设备）
    public static func readDeviceIds(device: IOBluetoothDevice) -> (vendorId: UInt16?, productId: UInt16?) {
        let vid = callUInt16(device, "vendorID").flatMap { $0 == 0 ? nil : $0 }
        let pid = callUInt16(device, "productID").flatMap { $0 == 0 ? nil : $0 }
        return (vid, pid)
    }

    /// 切换 Apple/Beats 设备的聆听模式（只信任 CoreAudio 'lstm' 写入且真实回读一致）
    public func setListeningMode(address: String, mode: FfiAncMode) throws -> FfiStatePatch? {
        guard let targetByte = Self.ancModeToByte(mode) else {
            throw FfiError.Unsupported(msg: "Unsupported Apple listening mode")
        }
        guard let device = findPairedDevice(address: address) else {
            throw FfiError.DeviceNotPaired(name: address)
        }
        guard device.isConnected() else {
            throw FfiError.DeviceDisconnected(address: address)
        }

        let devices = findMatchingAudioDevices(address: address)
        if devices.isEmpty {
            LidPopLogger.error("APPLE", "切换失败 addr=\(address): CoreAudio 中未找到任何包含该 MAC 的音频端点")
            throw FfiError.AudioEndpointNotFound(hint: address)
        }

        let summary = devices.map { "\($0.id)(\($0.uid), out=\($0.hasOutput))" }.joined(separator: "; ")
        LidPopLogger.debug("APPLE", "开始扫描 CoreAudio 端点 addr=\(address) target=\(targetByte) 匹配=[\(summary)]")

        let lstmTargets = scanLstmTargets(in: devices)
        let lsmsInfo = scanLsmsSummary(in: devices)
        if !lsmsInfo.isEmpty {
            LidPopLogger.debug("APPLE", "发现 'lsms' 属性: \(lsmsInfo.joined(separator: "; "))")
        }

        if lstmTargets.isEmpty {
            LidPopLogger.error("APPLE", "所有匹配 CoreAudio 端点及其 Control/Stream 均未暴露 'lstm' 属性")
            throw FfiError.NativeControlUnavailable(reason: "lstm_missing")
        }

        for t in lstmTargets {
            LidPopLogger.debug(
                "APPLE",
                "扫描到 'lstm' \(t.label)[\(t.scopeName)] size=\(t.size) settable=\(t.settable) cur=\(t.currentByte.map(String.init) ?? "nil") hex=\(t.rawHex)"
            )
        }

        let writable = lstmTargets.filter(\.settable)
        if writable.isEmpty {
            throw FfiError.NativeControlUnavailable(reason: "lstm_readonly")
        }

        var writeErrors: [String] = []
        for t in writable {
            let st = writeLstm(target: t, value: targetByte)
            if st != noErr {
                let errText = "\(t.label)[\(t.scopeName)] OSStatus=\(st)"
                writeErrors.append(errText)
                LidPopLogger.error("APPLE", "写入 'lstm' 失败: \(errText)")
                continue
            }

            Thread.sleep(forTimeInterval: 0.15)
            let readBack = readLstmValue(objectID: t.objectID, scope: t.scope)
            LidPopLogger.debug(
                "APPLE",
                "写入 'lstm' 返回 noErr \(t.label)[\(t.scopeName)] after=\(readBack.byte.map(String.init) ?? "nil") hex=\(readBack.hex)"
            )
            if readBack.byte == targetByte {
                return buildStatePatch(device: device, address: address, overrideMode: mode)
            }
            writeErrors.append("\(t.label)[\(t.scopeName)] readback=\(readBack.byte.map(String.init) ?? "nil")")
        }

        let detail = writeErrors.joined(separator: "; ")
        LidPopLogger.error("APPLE", "CoreAudio 'lstm' 切换未生效: \(detail)")
        throw FfiError.NativeControlUnavailable(reason: "lstm_unchanged:\(detail)")
    }

    /// 切换功能开关（目前支持入耳检测；对话感知在 macOS 端暂需系统控制中心）
    public func setToggle(address: String, key: String, enabled: Bool) throws -> FfiStatePatch? {
        guard let device = findPairedDevice(address: address) else {
            throw FfiError.DeviceNotPaired(name: address)
        }
        guard device.isConnected() else {
            throw FfiError.DeviceDisconnected(address: address)
        }

        switch key {
        case "ear_detection":
            guard Self.callSetBool(device, "setInEarDetect:", enabled) else {
                throw FfiError.Unsupported(msg: "In-ear detection toggle is unsupported on this device via macOS")
            }
            return buildStatePatch(device: device, address: address, overrideMode: nil)
        case "conversation_awareness":
            throw FfiError.Unsupported(msg: "Conversation awareness requires Control Center on macOS")
        default:
            throw FfiError.Unsupported(msg: "Unsupported native toggle: \(key)")
        }
    }

    private static func normalizeMac(_ address: String) -> String {
        address.lowercased().replacingOccurrences(of: "-", with: ":")
    }

    /// 读取最近一次 buildStatePatch/queryNativeState 单次快照产出的电量元信息（避免二次硬件查询引入 TOCTOU）
    public func lastBatteryMeta(address: String) -> NativeBatteryMeta? {
        batteryMetaLock.lock()
        defer { batteryMetaLock.unlock() }
        return lastBatteryMetaByMac[Self.normalizeMac(address)]
    }

    /// 查询已连接 Apple/Beats 设备的原生状态（聆听模式仅信 CoreAudio 'lstm'，辅以入耳与电量兜底）
    public func queryNativeState(address: String) -> FfiStatePatch? {
        let norm = Self.normalizeMac(address)
        guard let device = findPairedDevice(address: address), device.isConnected() else {
            batteryMetaLock.lock()
            lastBatteryMetaByMac.removeValue(forKey: norm)
            batteryMetaLock.unlock()
            return nil
        }
        guard Self.isAppleDevice(device) else {
            batteryMetaLock.lock()
            lastBatteryMetaByMac.removeValue(forKey: norm)
            batteryMetaLock.unlock()
            return nil
        }
        let patch = buildStatePatch(device: device, address: address, overrideMode: nil)
        if patch.noiseControl == nil && patch.wear == nil && patch.battery == nil {
            return nil
        }
        return patch
    }

    /// 查询已连接 Apple/Beats 设备的原生电量来源与充电位权威性（与 readBatteryState 共用同一套判定）
    public func queryBatteryMeta(address: String) -> NativeBatteryMeta? {
        guard let device = findPairedDevice(address: address), device.isConnected() else {
            return nil
        }
        guard Self.isAppleDevice(device) else {
            return nil
        }
        return Self.readBatterySnapshot(device: device)?.meta
    }

    // MARK: - 状态组装

    private func buildStatePatch(
        device: IOBluetoothDevice,
        address: String,
        overrideMode: FfiAncMode?
    ) -> FfiStatePatch {
        let caByte = readCoreAudioListeningMode(address: address)
        let ancMode = overrideMode ?? caByte.flatMap(Self.byteToAncMode)
        let noiseControl = ancMode.map {
            FfiNoiseControlState(mode: $0, level: nil, activeToggles: [])
        }

        let wear = Self.readWearState(device: device)
        let batterySnapshot = Self.readBatterySnapshot(device: device)
        let norm = Self.normalizeMac(address)
        batteryMetaLock.lock()
        if let meta = batterySnapshot?.meta {
            lastBatteryMetaByMac[norm] = meta
        } else {
            lastBatteryMetaByMac.removeValue(forKey: norm)
        }
        batteryMetaLock.unlock()
        let battery = batterySnapshot?.battery

        return FfiStatePatch(
            battery: battery,
            noiseControl: noiseControl,
            wear: wear,
            toggles: nil
        )
    }

    internal static func readWearState(device: IOBluetoothDevice) -> FfiWearState? {
        let primary = callUInt8(device, "primaryInEar").flatMap(decodeInEarByte)
        let secondary = callUInt8(device, "secondaryInEar").flatMap(decodeInEarByte)
        if primary != nil || secondary != nil {
            return FfiWearState(leftInEar: primary, rightInEar: secondary)
        }
        if callBool(device, "isInEarDetectionSupported") == true,
           let inEar = callBool(device, "inEar") {
            return FfiWearState(leftInEar: inEar, rightInEar: inEar)
        }
        return nil
    }

    internal static func readBatteryState(device: IOBluetoothDevice) -> FfiBatteryInfo? {
        readBatterySnapshot(device: device)?.battery
    }

    internal static func readBatterySnapshot(device: IOBluetoothDevice) -> (battery: FfiBatteryInfo, meta: NativeBatteryMeta)? {
        func validPercent(_ sel: String) -> UInt8? {
            guard let v = callUInt8(device, sel), (1...100).contains(v) else {
                return nil
            }
            return v
        }
        var left = validPercent("batteryPercentLeft")
        var right = validPercent("batteryPercentRight")
        var caseBox = validPercent("batteryPercentCase")
        var single = validPercent("batteryPercentSingle")
        var chargingLeft = false
        var chargingRight = false
        var chargingCase = false
        var chargingSingle = false
        var iopsMatched = false

        // 结合 IOPS 补全充电状态与缺失电量；仅在同 productId 唯一命中时采信，严禁按设备名猜配
        if let pid = readDeviceIds(device: device).productId {
            let matches = AccessoryPowerMonitor.readConnectedAppleBatteries()
                .filter { $0.productId == pid }
            if matches.count == 1, let iops = matches.first {
                left = left ?? iops.left
                right = right ?? iops.right
                caseBox = caseBox ?? iops.caseBox
                single = single ?? iops.single
                chargingLeft = iops.chargingLeft
                chargingRight = iops.chargingRight
                chargingCase = iops.chargingCase
                chargingSingle = iops.chargingSingle
                iopsMatched = true
            }
        }

        if left == nil && right == nil && caseBox == nil && single == nil {
            return nil
        }
        let info = FfiBatteryInfo(
            left: left,
            right: right,
            caseBox: caseBox,
            single: single,
            chargingLeft: left != nil && chargingLeft,
            chargingRight: right != nil && chargingRight,
            chargingCase: caseBox != nil && chargingCase,
            chargingSingle: single != nil && chargingSingle
        )
        let meta = NativeBatteryMeta(
            source: iopsMatched ? .nativeIops : .nativeIobt,
            chargingAuthoritative: iopsMatched
        )
        return (info, meta)
    }

    // MARK: - CoreAudio 'lstm' 实时事件监听（耳机端按键 / 控制中心切换模式）

    /// 从 CoreAudio DeviceUID（如 "00-97-F1-CC-CB-D3:output"）中提取并归一化蓝牙 MAC 地址
    internal static func extractMac(fromDeviceUID uid: String) -> String? {
        guard let regex = macRegex else { return nil }
        let range = NSRange(uid.startIndex..<uid.endIndex, in: uid)
        guard let match = regex.firstMatch(in: uid, options: [], range: range),
              let swiftRange = Range(match.range, in: uid) else {
            return nil
        }
        return uid[swiftRange].lowercased().replacingOccurrences(of: "-", with: ":")
    }

    /// 启动 CoreAudio 设备列表与 'lstm' 属性变更监听，无需轮询即可感知耳机按键或系统控制中心切换降噪
    public func startListeningModeMonitor(
        onChange: @escaping @Sendable (_ address: String, _ mode: FfiAncMode) -> Void
    ) {
        monitorQueue.async { [weak self] in
            guard let self else { return }
            self.onListeningModeChanged = onChange
            if !self.isMonitoring {
                self.isMonitoring = true
                var addr = AudioObjectPropertyAddress(
                    mSelector: kAudioHardwarePropertyDevices,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    self?.syncLstmListenersLocked(emitInitial: true)
                }
                let st = AudioObjectAddPropertyListenerBlock(
                    AudioObjectID(kAudioObjectSystemObject),
                    &addr,
                    self.monitorQueue,
                    block
                )
                if st == noErr {
                    self.deviceListListenerAddress = addr
                    self.deviceListListenerBlock = block
                    LidPopLogger.debug("APPLE", "已注册 CoreAudio 设备列表热插拔监听")
                } else {
                    LidPopLogger.error("APPLE", "注册 CoreAudio 设备列表监听失败 OSStatus=\(st)")
                }
            }
            self.syncLstmListenersLocked(emitInitial: true)
        }
    }

    /// 兜底重同步一次 'lstm' 监听器（用于捕捉蓝牙刚建链后延迟挂载的 Control/Stream 子对象）
    public func resyncListeningModeMonitor() {
        monitorQueue.async { [weak self] in
            guard let self, self.isMonitoring else { return }
            self.syncLstmListenersLocked(emitInitial: false)
        }
    }

    /// 停止并注销全部 CoreAudio 属性监听器
    public func stopListeningModeMonitor() {
        monitorQueue.sync {
            removeAllListenersLocked()
            onListeningModeChanged = nil
        }
    }

    private func removeAllListenersLocked() {
        isMonitoring = false
        if var addr = deviceListListenerAddress, let blk = deviceListListenerBlock {
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                monitorQueue,
                blk
            )
        }
        deviceListListenerAddress = nil
        deviceListListenerBlock = nil

        for (objId, entry) in lstmListeners {
            var addr = entry.address
            _ = AudioObjectRemovePropertyListenerBlock(objId, &addr, monitorQueue, entry.block)
        }
        lstmListeners.removeAll()
    }

    private func syncLstmListenersLocked(emitInitial: Bool) {
        let scopes: [AudioObjectPropertyScope] = [
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyScopeOutput,
            kAudioObjectPropertyScopeInput,
        ]
        var desired: [AudioObjectID: (mac: String, readScope: AudioObjectPropertyScope, label: String)] = [:]

        for devId in allAudioDeviceIDs() {
            guard let uid = audioStringProp(devId, kAudioDevicePropertyDeviceUID),
                  let mac = Self.extractMac(fromDeviceUID: uid) else {
                continue
            }
            let name = audioStringProp(devId, kAudioObjectPropertyName) ?? "?"
            let candidate = AudioCandidate(
                id: devId,
                uid: uid,
                name: name,
                hasOutput: deviceHasOutputStreams(devId)
            )
            for (objId, label) in collectSubObjects(for: candidate) {
                if desired[objId] != nil { continue }
                for scope in scopes {
                    var pa = AudioObjectPropertyAddress(
                        mSelector: Self.selectorLSTM,
                        mScope: scope,
                        mElement: kAudioObjectPropertyElementMain
                    )
                    guard AudioObjectHasProperty(objId, &pa) else { continue }
                    var size: UInt32 = 0
                    guard AudioObjectGetPropertyDataSize(objId, &pa, 0, nil, &size) == noErr,
                          size > 0 else {
                        continue
                    }
                    desired[objId] = (mac, scope, label)
                    break
                }
            }
        }

        // 移除已断开或失效的监听对象（已销毁对象可能返回非零 OSStatus，直接忽略）
        for (objId, entry) in lstmListeners where desired[objId] == nil {
            var addr = entry.address
            _ = AudioObjectRemovePropertyListenerBlock(objId, &addr, monitorQueue, entry.block)
            lstmListeners.removeValue(forKey: objId)
            LidPopLogger.debug("APPLE", "注销 'lstm' 监听 \(entry.label) mac=\(entry.mac)")
        }

        // 为新出现的包含 'lstm' 的对象挂上属性监听
        for (objId, info) in desired where lstmListeners[objId] == nil {
            var listenAddr = AudioObjectPropertyAddress(
                mSelector: Self.selectorLSTM,
                mScope: kAudioObjectPropertyScopeWildcard,
                mElement: kAudioObjectPropertyElementWildcard
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.handleLstmPropertyChangedLocked(objectID: objId)
            }
            let st = AudioObjectAddPropertyListenerBlock(objId, &listenAddr, monitorQueue, block)
            if st == noErr {
                lstmListeners[objId] = LstmListenerEntry(
                    address: listenAddr,
                    block: block,
                    mac: info.mac,
                    readScope: info.readScope,
                    label: info.label
                )
                let initialMode = readLstmMode(objectID: objId, preferredScope: info.readScope)
                LidPopLogger.debug(
                    "APPLE",
                    "注册 'lstm' 监听成功 \(info.label) mac=\(info.mac) 初始模式=\(initialMode.map { "\($0)" } ?? "nil")"
                )
                if emitInitial, let initialMode {
                    onListeningModeChanged?(info.mac, initialMode)
                }
            } else {
                LidPopLogger.error(
                    "APPLE",
                    "注册 'lstm' 监听失败 \(info.label) mac=\(info.mac) OSStatus=\(st)"
                )
            }
        }
    }

    private func handleLstmPropertyChangedLocked(objectID: AudioObjectID) {
        guard let entry = lstmListeners[objectID] else { return }
        guard let mode = readLstmMode(objectID: objectID, preferredScope: entry.readScope) else {
            return
        }
        LidPopLogger.debug(
            "APPLE",
            "收到 CoreAudio 'lstm' 变更通知 \(entry.label) mac=\(entry.mac) mode=\(mode)"
        )
        onListeningModeChanged?(entry.mac, mode)
    }

    private func readLstmMode(
        objectID: AudioObjectID,
        preferredScope: AudioObjectPropertyScope
    ) -> FfiAncMode? {
        let scopes = [
            preferredScope,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyScopeOutput,
            kAudioObjectPropertyScopeInput,
        ]
        var tried: Set<AudioObjectPropertyScope> = []
        for scope in scopes where tried.insert(scope).inserted {
            if let b = readLstmValue(objectID: objectID, scope: scope).byte,
               let mode = Self.byteToAncMode(b) {
                return mode
            }
        }
        return nil
    }

    // MARK: - CoreAudio HAL 全端点扫描与 'lstm' / 'lsms' 读写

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
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids
    }

    private func findMatchingAudioDevices(address: String) -> [AudioCandidate] {
        let macDash = address.uppercased().replacingOccurrences(of: ":", with: "-")
        let ids = allAudioDeviceIDs()

        var matched: [AudioCandidate] = []
        for id in ids {
            let uid = audioStringProp(id, kAudioDevicePropertyDeviceUID) ?? ""
            guard uid.uppercased().contains(macDash) else { continue }
            let name = audioStringProp(id, kAudioObjectPropertyName) ?? "?"
            let hasOut = deviceHasOutputStreams(id)
            matched.append(AudioCandidate(id: id, uid: uid, name: name, hasOutput: hasOut))
        }
        // 优先排 :output 端点
        return matched.sorted { a, b in
            let aOut = a.hasOutput || a.uid.lowercased().contains(":output")
            let bOut = b.hasOutput || b.uid.lowercased().contains(":output")
            if aOut != bOut { return aOut && !bOut }
            return a.id < b.id
        }
    }

    private func deviceHasOutputStreams(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr && size > 0
    }

    private func audioStringProp(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var s: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &s) { ptr in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, ptr)
        }
        return status == noErr ? (s as String) : nil
    }

    private func collectSubObjects(for dev: AudioCandidate) -> [(AudioObjectID, String)] {
        var objects: [(AudioObjectID, String)] = [(dev.id, "dev(\(dev.id),\(dev.uid))")]
        var seen: Set<AudioObjectID> = [dev.id]

        // 1. kAudioObjectPropertyControlList
        var ctrlAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyControlList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var ctrlSize: UInt32 = 0
        if AudioObjectHasProperty(dev.id, &ctrlAddr),
           AudioObjectGetPropertyDataSize(dev.id, &ctrlAddr, 0, nil, &ctrlSize) == noErr,
           ctrlSize > 0 {
            var ctrls = [AudioObjectID](repeating: 0, count: Int(ctrlSize) / MemoryLayout<AudioObjectID>.size)
            if AudioObjectGetPropertyData(dev.id, &ctrlAddr, 0, nil, &ctrlSize, &ctrls) == noErr {
                for c in ctrls where seen.insert(c).inserted {
                    objects.append((c, "ctrl(\(c)->\(dev.id))"))
                }
            }
        }

        // 2. kAudioDevicePropertyStreams (global / output / input)
        for (sn, sc) in [
            ("glob", kAudioObjectPropertyScopeGlobal),
            ("out", kAudioObjectPropertyScopeOutput),
            ("in", kAudioObjectPropertyScopeInput),
        ] {
            var stAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: sc,
                mElement: kAudioObjectPropertyElementMain
            )
            var stSize: UInt32 = 0
            if AudioObjectHasProperty(dev.id, &stAddr),
               AudioObjectGetPropertyDataSize(dev.id, &stAddr, 0, nil, &stSize) == noErr,
               stSize > 0 {
                var streams = [AudioObjectID](repeating: 0, count: Int(stSize) / MemoryLayout<AudioObjectID>.size)
                if AudioObjectGetPropertyData(dev.id, &stAddr, 0, nil, &stSize, &streams) == noErr {
                    for s in streams where seen.insert(s).inserted {
                        objects.append((s, "stream(\(s),\(sn)->\(dev.id))"))
                    }
                }
            }
        }

        return objects
    }

    private func scanLstmTargets(in devices: [AudioCandidate]) -> [LstmTarget] {
        let scopes: [(String, AudioObjectPropertyScope)] = [
            ("global", kAudioObjectPropertyScopeGlobal),
            ("output", kAudioObjectPropertyScopeOutput),
            ("input", kAudioObjectPropertyScopeInput),
        ]
        var results: [LstmTarget] = []
        for dev in devices {
            for (objId, label) in collectSubObjects(for: dev) {
                for (scopeName, scope) in scopes {
                    var pa = AudioObjectPropertyAddress(
                        mSelector: Self.selectorLSTM,
                        mScope: scope,
                        mElement: kAudioObjectPropertyElementMain
                    )
                    guard AudioObjectHasProperty(objId, &pa) else { continue }
                    var size: UInt32 = 0
                    guard AudioObjectGetPropertyDataSize(objId, &pa, 0, nil, &size) == noErr, size > 0 else {
                        continue
                    }
                    var settable: DarwinBoolean = false
                    _ = AudioObjectIsPropertySettable(objId, &pa, &settable)
                    let read = readLstmValue(objectID: objId, scope: scope)
                    results.append(LstmTarget(
                        objectID: objId,
                        label: label,
                        scope: scope,
                        scopeName: scopeName,
                        size: size,
                        settable: settable.boolValue,
                        currentByte: read.byte,
                        rawHex: read.hex
                    ))
                }
            }
        }
        return results
    }

    private func scanLsmsSummary(in devices: [AudioCandidate]) -> [String] {
        let scopes: [(String, AudioObjectPropertyScope)] = [
            ("global", kAudioObjectPropertyScopeGlobal),
            ("output", kAudioObjectPropertyScopeOutput),
            ("input", kAudioObjectPropertyScopeInput),
        ]
        var items: [String] = []
        for dev in devices {
            for (objId, label) in collectSubObjects(for: dev) {
                for (scopeName, scope) in scopes {
                    var pa = AudioObjectPropertyAddress(
                        mSelector: Self.selectorLSMS,
                        mScope: scope,
                        mElement: kAudioObjectPropertyElementMain
                    )
                    guard AudioObjectHasProperty(objId, &pa) else { continue }
                    var size: UInt32 = 0
                    guard AudioObjectGetPropertyDataSize(objId, &pa, 0, nil, &size) == noErr, size > 0 else {
                        continue
                    }
                    var buf = [UInt8](repeating: 0, count: Int(size))
                    var rsz = size
                    let st = AudioObjectGetPropertyData(objId, &pa, 0, nil, &rsz, &buf)
                    let hex = buf.prefix(Int(rsz)).map { String(format: "%02x", $0) }.joined(separator: " ")
                    items.append("\(label)[\(scopeName)] st=\(st) size=\(size) hex=\(hex)")
                }
            }
        }
        return items
    }

    private func readLstmValue(objectID: AudioObjectID, scope: AudioObjectPropertyScope) -> (byte: UInt8?, hex: String) {
        var pa = AudioObjectPropertyAddress(
            mSelector: Self.selectorLSTM,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(objectID, &pa, 0, nil, &size) == noErr, size > 0 else {
            return (nil, "")
        }
        var buf = [UInt8](repeating: 0, count: Int(size))
        var rsz = size
        guard AudioObjectGetPropertyData(objectID, &pa, 0, nil, &rsz, &buf) == noErr else {
            return (nil, "")
        }
        let actual = buf.prefix(Int(rsz))
        let hex = actual.map { String(format: "%02x", $0) }.joined(separator: " ")
        if rsz == 4 {
            let val = UInt32(buf[0]) | (UInt32(buf[1]) << 8) | (UInt32(buf[2]) << 16) | (UInt32(buf[3]) << 24)
            return (UInt8(truncatingIfNeeded: val), hex)
        } else if rsz == 1 {
            return (buf[0], hex)
        }
        return (nil, hex)
    }

    private func writeLstm(target: LstmTarget, value: UInt8) -> OSStatus {
        var pa = AudioObjectPropertyAddress(
            mSelector: Self.selectorLSTM,
            mScope: target.scope,
            mElement: kAudioObjectPropertyElementMain
        )
        if target.size == 1 {
            var v = value
            return AudioObjectSetPropertyData(target.objectID, &pa, 0, nil, 1, &v)
        }
        var v = UInt32(value)
        return AudioObjectSetPropertyData(target.objectID, &pa, 0, nil, UInt32(MemoryLayout<UInt32>.size), &v)
    }

    private func readCoreAudioListeningMode(address: String) -> UInt8? {
        let devices = findMatchingAudioDevices(address: address)
        let targets = scanLstmTargets(in: devices)
        return targets.compactMap(\.currentByte).first
    }

    // MARK: - 工具方法与 ObjC IMP 安全调用

    private func findPairedDevice(address: String) -> IOBluetoothDevice? {
        let want = address.lowercased().replacingOccurrences(of: "-", with: ":")
        let list = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        return list.first {
            ($0.addressString ?? "").lowercased().replacingOccurrences(of: "-", with: ":") == want
        }
    }

    private static func ancModeToByte(_ mode: FfiAncMode) -> UInt8? {
        switch mode {
        case .off: return 1
        case .noiseCancellation: return 2
        case .transparency: return 3
        case .adaptive: return 4
        case .custom: return nil
        }
    }

    private static func byteToAncMode(_ b: UInt8) -> FfiAncMode? {
        switch b {
        case 1: return .off
        case 2: return .noiseCancellation
        case 3: return .transparency
        case 4: return .adaptive
        default: return nil
        }
    }

    private static func decodeInEarByte(_ b: UInt8) -> Bool? {
        switch b {
        case 0: return true   // 入耳
        case 1, 2: return false // 离耳 / 在盒
        default: return nil
        }
    }

    private static func callBool(_ target: NSObject, _ name: String) -> Bool? {
        let sel = Selector(name)
        guard target.responds(to: sel), let imp = target.method(for: sel) else { return nil }
        typealias Fn = @convention(c) (NSObject, Selector) -> Bool
        return unsafeBitCast(imp, to: Fn.self)(target, sel)
    }

    private static func callUInt8(_ target: NSObject, _ name: String) -> UInt8? {
        let sel = Selector(name)
        guard target.responds(to: sel), let imp = target.method(for: sel) else { return nil }
        typealias Fn = @convention(c) (NSObject, Selector) -> UInt8
        return unsafeBitCast(imp, to: Fn.self)(target, sel)
    }

    private static func callUInt16(_ target: NSObject, _ name: String) -> UInt16? {
        let sel = Selector(name)
        guard target.responds(to: sel), let imp = target.method(for: sel) else { return nil }
        typealias Fn = @convention(c) (NSObject, Selector) -> UInt16
        return unsafeBitCast(imp, to: Fn.self)(target, sel)
    }

    private static func callSetBool(_ target: NSObject, _ name: String, _ val: Bool) -> Bool {
        let sel = Selector(name)
        guard target.responds(to: sel), let imp = target.method(for: sel) else { return false }
        typealias Fn = @convention(c) (NSObject, Selector, Bool) -> Void
        unsafeBitCast(imp, to: Fn.self)(target, sel, val)
        return true
    }
}
