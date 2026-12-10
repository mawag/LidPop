import Foundation
import IOBluetooth

/// 定期采样已配对设备的系统连接状态，只在状态变化时写日志。
///
/// 目的是收集数据：戴着耳机正常使用时，系统报告的连接状态会不会抖动（短暂断开又重连）。
/// 这决定了以后能不能用"系统连接事件"来区分"一直在用"和"重新到场"。目前只记日志，不影响任何行为。
public final class BluetoothConnectionWatcher {
    private let queue = DispatchQueue(label: "lidpop.bt-connection-watcher", qos: .utility)
    private var timer: DispatchSourceTimer?
    /// 地址 -> 上次采样到的连接状态（只在 queue 上访问）
    private var last: [String: Bool] = [:]
    private var isFirstSample = true

    public init() {}

    public func start(interval: TimeInterval = 3.0) {
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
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
        for d in devices {
            let addr = (d.addressString ?? "").lowercased().replacingOccurrences(of: "-", with: ":")
            guard !addr.isEmpty else { continue }
            let connected = d.isConnected()
            now[addr] = connected
            let name = d.name ?? "(无名设备)"
            if isFirstSample {
                LidPopLogger.info("BT", "连接状态初始快照: \(name) \(addr) connected=\(connected)")
            } else if let before = last[addr], before != connected {
                LidPopLogger.info("BT", "系统连接状态变化: \(name) \(addr) \(before ? "已连接" : "未连接") -> \(connected ? "已连接" : "未连接")")
            } else if last[addr] == nil {
                LidPopLogger.info("BT", "发现新的已配对设备: \(name) \(addr) connected=\(connected)")
            }
        }
        // 设备从已配对列表里消失（被用户移除）
        for (addr, _) in last where now[addr] == nil {
            LidPopLogger.info("BT", "已配对设备被移除: \(addr)")
        }
        last = now
        isFirstSample = false
    }
}
