import AppKit
import SwiftUI

/// 独立的耳机电池分析窗口控制器（840×588 一屏桌面 GUI，透明一体化标题栏）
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
            w.makeFirstResponder(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = BatteryAnalyticsView(state: state)
        let host = NSHostingController(rootView: view)
        let w = NSWindow(contentViewController: host)
        w.title = L10n.t("battery.window.title")
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isMovableByWindowBackground = true
        w.contentMinSize = NSSize(width: 780, height: 540)
        w.setContentSize(NSSize(width: 840, height: 588))
        w.center()
        w.isReleasedWhenClosed = false
        w.initialFirstResponder = nil
        self.window = w
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func updateLocalizedTitle() {
        window?.title = L10n.t("battery.window.title")
    }

    var isVisible: Bool {
        window?.isVisible == true
    }
}
