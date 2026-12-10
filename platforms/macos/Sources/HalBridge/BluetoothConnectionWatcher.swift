import Foundation
import IOBluetooth

/// 定期采样已配对设备的系统连接状态，状态变化时写日志并通知上层刷新。
public final class BluetoothConnectionWatcher {
    private let queue = DispatchQueue(label: "lidpop.bt-connection-watcher", qos: .utility)
    private var timer: DispatchSourceTimer?
    /// 地址 -> 上次采样到的连接状态（只在 queue 上访问）
    private var last: [String: Bool] = [:]
    private var isFirstSample = true
    private var onConnectionChanged: (@Sendable () -> Void)?

    public init() {}

    public func start(interval: TimeInterval = 3.0, onChange: (@Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            self.onConnectionChanged = onChange
            guard self.timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now(), repeating: interval)
            t.setEventHandler { [weak self] in self?.sample() }
            t.resume()
            self.timer = t
            LidPopLogger.debug("BT", "连接状态采样已启动，间隔 \(interval)s")
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.timer?.cancel()
            self?.timer = nil
        }
    }

    private func sample() {
        let devices = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        var now: [String: Bool] = [:]
        var changed = false
        for d in devices {
            let addr = (d.addressString ?? "").lowercased().replacingOccurrences(of: "-", with: ":")
            guard !addr.isEmpty else { continue }
            let connected = d.isConnected()
            now[addr] = connected
            let name = d.name ?? "(无名设备)"
            if isFirstSample {
                LidPopLogger.info("BT", "连接状态初始快照: \(name) \(addr) connected=\(connected)")
            } else if let before = last[addr], before != connected {
                changed = true
                LidPopLogger.info("BT", "系统连接状态变化: \(name) \(addr) \(before ? "已连接" : "未连接") -> \(connected ? "已连接" : "未连接")")
            } else if last[addr] == nil {
                changed = true
                LidPopLogger.info("BT", "发现新的已配对设备: \(name) \(addr) connected=\(connected)")
            }
        }
        // 设备从已配对列表里消失（被用户移除）
        for (addr, _) in last where now[addr] == nil {
            changed = true
            LidPopLogger.info("BT", "已配对设备被移除: \(addr)")
        }
        last = now
        isFirstSample = false
        if changed, let callback = onConnectionChanged {
            callback()
        }
    }
}
