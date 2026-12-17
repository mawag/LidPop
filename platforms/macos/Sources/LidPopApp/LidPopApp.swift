import HalBridge
import LidPopFFI
import SwiftUI

@main
struct LidPopApp: App {
    @StateObject private var state = AppState()

    init() {
        // 蓝牙授权探针子进程走到这里就打印结果退出，不会创建 AppState 和菜单栏图标
        BluetoothAvailabilityMonitor.runProbeIfRequested()
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(state: state)
        } label: {
            if state.menuBarDisplayStyle == .iconAndBattery, let badge = state.menuBarBatteryBadge {
                HStack(spacing: 4) {
                    Image(systemName: badge.isOverEar ? "headphones" : "airpodspro")
                    Text("\(badge.percent)%")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                    if badge.isLow {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                }
            } else {
                Image(systemName: "airpodspro")
            }
        }
        .menuBarExtraStyle(.window)
    }
}
