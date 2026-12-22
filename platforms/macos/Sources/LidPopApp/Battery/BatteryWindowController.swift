import AppKit
import SwiftUI

/// 独立的耳机电池分析窗口控制器（保持与 SettingsWindowController 一致的轻量风格）
@MainActor
final class BatteryWindowController {
    private var window: NSWindow?

    func show(state: AppState, selectedMac: String? = nil) {
        if let mac = selectedMac, !mac.isEmpty {
            state.selectedBatteryMac = AppState.normMac(mac)
        }
        if let w = window {
            w.title = L10n.t("battery.window.title")
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = BatteryAnalyticsView(state: state)
        let host = NSHostingController(rootView: view)
        let w = NSWindow(contentViewController: host)
        w.title = L10n.t("battery.window.title")
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.contentMinSize = NSSize(width: 720, height: 540)
        w.setContentSize(NSSize(width: 780, height: 620))
        w.center()
        w.isReleasedWhenClosed = false
        self.window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func updateLocalizedTitle() {
        window?.title = L10n.t("battery.window.title")
    }

    var isVisible: Bool {
        window?.isVisible == true
    }
}
