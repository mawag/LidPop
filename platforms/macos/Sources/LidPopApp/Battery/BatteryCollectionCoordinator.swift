import AppKit
import Foundation
import HalBridge
import LidPopFFI

/// 耳机电池采样与系统休眠/唤醒边界事件协调器（所有写盘操作均放在串行后台队列执行）
final class BatteryCollectionCoordinator: @unchecked Sendable {
    private let queue = DispatchQueue(label: "lidpop.battery-collector", qos: .utility)
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private weak var runtime: LidPopRuntime?

    func start(runtime: LidPopRuntime) {
        self.runtime = runtime
        guard sleepObserver == nil else { return }
        let nc = NSWorkspace.shared.notificationCenter
        sleepObserver = nc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.recordSystemEvent(.systemSleep)
        }
        wakeObserver = nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.recordSystemEvent(.systemWake)
        }
        LidPopLogger.debug("BATTERY", "电池采集协调器已启动（含系统休眠/唤醒监听）")
    }

    func stop() {
        let nc = NSWorkspace.shared.notificationCenter
        if let obs = sleepObserver {
            nc.removeObserver(obs)
            sleepObserver = nil
        }
        if let obs = wakeObserver {
            nc.removeObserver(obs)
            wakeObserver = nil
        }
        runtime = nil
    }

    func recordSystemEvent(_ kind: FfiSampleEventKind) {
        guard let rt = runtime else { return }
        queue.async {
            rt.recordBatterySystemEvent(kind: kind)
        }
    }

    /// 异步批量提交一组已配对设备的电池快照
    func enqueue(samples: [FfiBatterySampleInput], onWritten: (@Sendable () -> Void)? = nil) {
        guard !samples.isEmpty, let rt = runtime else { return }
        queue.async {
            var anyWritten = false
            for sample in samples {
                if rt.recordBatterySample(input: sample) {
                    anyWritten = true
                }
            }
            if anyWritten {
                onWritten?()
            }
        }
    }
}
