import Foundation
import IOBluetooth

/// 接收 IOBluetoothDevice 实时连接回调的 ObjC 桥接对象
private final class ConnectNotificationTarget: NSObject {
    private let handler: (IOBluetoothDevice) -> Void

    init(handler: @escaping (IOBluetoothDevice) -> Void) {
        self.handler = handler
    }

    @objc func deviceConnected(_ notification: IOBluetoothUserNotification?, device: IOBluetoothDevice?) {
        guard let device else { return }
        handler(device)
    }
}

/// 定期采样已配对设备的系统连接状态及 Apple 设备电量/佩戴快照，变化时写日志并通知上层刷新。
public final class BluetoothConnectionWatcher {
    /// 只读内存快照，用于 3 秒采样期间对已连接 Apple 设备的电量和佩戴做脏检查
    private struct NativeSnapshot: Equatable {
        let left: UInt8?
        let right: UInt8?
        let caseBox: UInt8?
        let single: UInt8?
        let chargingLeft: Bool
        let chargingRight: Bool
        let chargingCase: Bool
        let chargingSingle: Bool
        let leftInEar: Bool?
        let rightInEar: Bool?

        init(device: IOBluetoothDevice) {
            let bat = AppleNativeControlBridge.readBatteryState(device: device)
            let wear = AppleNativeControlBridge.readWearState(device: device)
            self.left = bat?.left
            self.right = bat?.right
            self.caseBox = bat?.caseBox
            self.single = bat?.single
            self.chargingLeft = bat?.chargingLeft ?? false
            self.chargingRight = bat?.chargingRight ?? false
            self.chargingCase = bat?.chargingCase ?? false
            self.chargingSingle = bat?.chargingSingle ?? false
            self.leftInEar = wear?.leftInEar
            self.rightInEar = wear?.rightInEar
        }
    }

    /// 连续多少次采样看到经典蓝牙会话处于 .unsupported 才判定卡死，避免瞬态误判
    private static let classicUnsupportedConfirmThreshold = 2

    private let queue = DispatchQueue(label: "lidpop.bt-connection-watcher", qos: .utility)
    private var timer: DispatchSourceTimer?
    /// 地址 -> 上次采样到的连接状态（只在 queue 上访问）
    private var last: [String: Bool] = [:]
    /// 地址 -> 上次采样到的系统显示名称（只在 queue 上访问，用于感知系统设置里的改名）
    private var lastNames: [String: String] = [:]
    /// 地址 -> 上次采样到的已连接 Apple 设备电量/佩戴快照（只在 queue 上访问）
    private var lastNative: [String: NativeSnapshot] = [:]
    /// 连续命中经典蓝牙会话 .unsupported 的采样次数（只在 queue 上访问）
    private var consecutiveClassicUnsupportedCount = 0
    private var isFirstSample = true
    private var onConnectionChanged: (@Sendable () -> Void)?
    private var onNativeStateChanged: (@Sendable () -> Void)?
    private var onClassicSessionUnsupported: (@Sendable () -> Void)?
    private var onBatteryTick: (@Sendable () -> Void)?
    private var batteryTickInterval: TimeInterval = 30.0
    private var lastBatteryTickAt: Date = .distantPast
    private var connectTarget: ConnectNotificationTarget?
    private var connectNotification: IOBluetoothUserNotification?

    public init() {}

    public func start(
        interval: TimeInterval = 3.0,
        batteryTickInterval: TimeInterval = 30.0,
        onChange: (@Sendable () -> Void)? = nil,
        onNativeStateChanged: (@Sendable () -> Void)? = nil,
        onClassicSessionUnsupported: (@Sendable () -> Void)? = nil,
        onBatteryTick: (@Sendable () -> Void)? = nil
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.onConnectionChanged = onChange
            self.onNativeStateChanged = onNativeStateChanged
            self.onClassicSessionUnsupported = onClassicSessionUnsupported
            self.onBatteryTick = onBatteryTick
            self.batteryTickInterval = max(interval, batteryTickInterval)
            self.lastBatteryTickAt = .distantPast
            self.consecutiveClassicUnsupportedCount = 0
            guard self.timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now(), repeating: interval)
            t.setEventHandler { [weak self] in self?.sample() }
            t.resume()
            self.timer = t
            LidPopLogger.debug("BT", "连接状态采样已启动，间隔 \(interval)s")
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connectNotification == nil else { return }
            let target = ConnectNotificationTarget { [weak self] device in
                guard ClassicBluetoothBridge.isHeadphoneDevice(device) else { return }
                self?.queue.async {
                    self?.sample()
                }
            }
            self.connectTarget = target
            self.connectNotification = IOBluetoothDevice.register(
                forConnectNotifications: target,
                selector: #selector(ConnectNotificationTarget.deviceConnected(_:device:))
            )
            LidPopLogger.debug("BT", "系统蓝牙连接实时通知注册=\(self.connectNotification != nil)")
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.timer?.cancel()
            self?.timer = nil
        }
        let clearConnect: () -> Void = { [weak self] in
            self?.connectNotification?.unregister()
            self?.connectNotification = nil
            self?.connectTarget = nil
        }
        if Thread.isMainThread {
            clearConnect()
        } else {
            DispatchQueue.main.async(execute: clearConnect)
        }
    }

    private func sample() {
        let devices = ((IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? [])
            .filter(ClassicBluetoothBridge.isHeadphoneDevice)
        var now: [String: Bool] = [:]
        var nowNames: [String: String] = [:]
        var nowNative: [String: NativeSnapshot] = [:]
        var changed = false
        var nativeChanged = false
        for d in devices {
            let addr = (d.addressString ?? "").lowercased().replacingOccurrences(of: "-", with: ":")
            guard !addr.isEmpty else { continue }
            let connected = d.isConnected()
            now[addr] = connected
            let rawName = ClassicBluetoothBridge.displayName(of: d)
            let name = rawName.isEmpty ? "(无名设备)" : rawName
            nowNames[addr] = rawName
            if connected && AppleNativeControlBridge.isAppleDevice(d) {
                let snap = NativeSnapshot(device: d)
                nowNative[addr] = snap
                if !isFirstSample, last[addr] == true, let prev = lastNative[addr], prev != snap {
                    nativeChanged = true
                    LidPopLogger.debug("BT", "Apple 原生电量或佩戴变化: \(name) \(addr)")
                }
            }
            if isFirstSample {
                LidPopLogger.info("BT", "连接状态初始快照: \(name) \(addr) connected=\(connected)")
            } else {
                if let before = last[addr], before != connected {
                    changed = true
                    LidPopLogger.info("BT", "系统连接状态变化: \(name) \(addr) \(before ? "已连接" : "未连接") -> \(connected ? "已连接" : "未连接")")
                } else if last[addr] == nil {
                    changed = true
                    LidPopLogger.info("BT", "发现新的已配对设备: \(name) \(addr) connected=\(connected)")
                }
                if let prevName = lastNames[addr], prevName != rawName {
                    changed = true
                    LidPopLogger.info("BT", "已配对设备名称变化: \(addr) \(prevName) -> \(rawName)")
                }
            }
        }
        // 设备从已配对列表里消失（被用户移除）
        for (addr, _) in last where now[addr] == nil {
            changed = true
            LidPopLogger.info("BT", "已配对设备被移除: \(addr)")
        }
        last = now
        lastNames = nowNames
        lastNative = nowNative
        isFirstSample = false
        if changed {
            onConnectionChanged?()
        } else if nativeChanged {
            onNativeStateChanged?()
        }

        // 有已连接耳机时按独立低频节拍（默认 30s）驱动电池与音频工况快照，避免每 3s 轮询 CoreAudio；
        // 若本次采样已因连接或原生电量变化触发上层刷新，则顺带重置节拍避免重复触发。
        if now.values.contains(true) {
            let nowDate = Date()
            if changed || nativeChanged {
                lastBatteryTickAt = nowDate
            } else if nowDate.timeIntervalSince(lastBatteryTickAt) >= batteryTickInterval {
                lastBatteryTickAt = nowDate
                onBatteryTick?()
            }
        } else {
            lastBatteryTickAt = .distantPast
        }

        // 检查底层经典蓝牙会话是否被 bluetoothd 锁死在 .unsupported
        if ClassicBluetoothBridge.classicSessionState() == .unsupported {
            consecutiveClassicUnsupportedCount += 1
            if consecutiveClassicUnsupportedCount == Self.classicUnsupportedConfirmThreshold {
                LidPopLogger.error(
                    "BT",
                    "检测到经典蓝牙会话连续 \(consecutiveClassicUnsupportedCount) 次处于 unsupported，已通知上层尝试恢复"
                )
            }
            if consecutiveClassicUnsupportedCount >= Self.classicUnsupportedConfirmThreshold {
                onClassicSessionUnsupported?()
            }
        } else {
            if consecutiveClassicUnsupportedCount >= Self.classicUnsupportedConfirmThreshold {
                LidPopLogger.info("BT", "经典蓝牙会话已脱离 unsupported 状态")
            }
            consecutiveClassicUnsupportedCount = 0
        }
    }
}
