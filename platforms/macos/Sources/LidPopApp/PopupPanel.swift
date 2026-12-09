import AppKit
import HalBridge
import LidPopFFI
import SwiftUI

/// 多显示器场景下弹窗出现的目标屏幕策略
enum PopupScreenMode: String, CaseIterable, Identifiable {
    /// 当前活跃窗口所在的屏幕（默认，避免鼠标停在副屏边缘导致弹窗跑偏）
    case active
    /// 固定在主屏幕（菜单栏/主显示器）
    case primary
    /// 跟随鼠标指针所在的屏幕
    case mouse

    var id: String { rawValue }

    var title: String {
        switch self {
        case .active: return "当前活跃屏幕"
        case .primary: return "固定主屏幕"
        case .mouse: return "鼠标所在屏幕"
        }
    }

    private static let defaultsKey = "lidpop.popupScreenMode"

    static var current: PopupScreenMode {
        get {
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let mode = PopupScreenMode(rawValue: raw) else {
                return .active
            }
            return mode
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }
}

/// 无焦点悬浮面板：不抢占当前全屏 IDE/视频的键盘焦点，不切桌面，不退出全屏
final class FloatingPopupPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PopupWindowController {
    private var panel: FloatingPopupPanel?
    private var hostingView: NSHostingView<PopupCardView>?
    private var currentDeviceId: String?
    /// 动画代际号，防止旧 dismiss 动画回调把刚弹出的新窗口 orderOut
    private var animationGeneration: UInt64 = 0

    private let panelSize = NSSize(width: 332, height: 326)

    func show(device: FfiHeadphoneState, state: AppState) {
        if currentDeviceId == device.id, let panel, panel.isVisible {
            hostingView?.rootView = PopupCardView(device: device, state: state)
            return
        }

        let targetFrame = computeFrame()
        let startFrame = NSRect(
            x: targetFrame.origin.x,
            y: targetFrame.origin.y - 24,
            width: targetFrame.width,
            height: targetFrame.height
        )

        let p: FloatingPopupPanel
        if let existing = panel {
            p = existing
        } else {
            p = FloatingPopupPanel(
                contentRect: startFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.isMovableByWindowBackground = true

            // 系统级毛玻璃背景（24pt 圆角 + 细腻高光描边）
            let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: panelSize))
            blur.material = .hudWindow
            blur.blendingMode = .behindWindow
            blur.state = .active
            blur.wantsLayer = true
            blur.layer?.cornerRadius = 24
            blur.layer?.masksToBounds = true
            blur.layer?.borderWidth = 0.75
            blur.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
            blur.autoresizingMask = [.width, .height]

            let host = NSHostingView(rootView: PopupCardView(device: device, state: state))
            host.frame = blur.bounds
            host.autoresizingMask = [.width, .height]
            blur.addSubview(host)

            p.contentView = blur
            self.panel = p
            self.hostingView = host
        }

        animationGeneration += 1
        currentDeviceId = device.id
        hostingView?.rootView = PopupCardView(device: device, state: state)
        p.setFrame(startFrame, display: true)
        p.alphaValue = 0
        // 关键：只 orderFrontRegardless，绝不 activate 应用，避免切走全屏
        p.orderFrontRegardless()
        LidPopLogger.log("UI", "显示悬浮弹窗: \(device.name) frame=\(Int(targetFrame.origin.x)),\(Int(targetFrame.origin.y))")

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.32
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
            p.animator().setFrame(targetFrame, display: true)
            p.animator().alphaValue = 1
        }
    }

    func update(device: FfiHeadphoneState, state: AppState) {
        guard currentDeviceId == device.id, let panel, panel.isVisible else { return }
        hostingView?.rootView = PopupCardView(device: device, state: state)
    }

    func dismiss(deviceId: String?) {
        guard let panel, panel.isVisible else { return }
        if let deviceId, let cur = currentDeviceId, deviceId != cur {
            return
        }
        let endFrame = NSRect(
            x: panel.frame.origin.x,
            y: panel.frame.origin.y - 16,
            width: panel.frame.width,
            height: panel.frame.height
        )
        animationGeneration += 1
        let expectedGen = animationGeneration
        currentDeviceId = nil
        LidPopLogger.log("UI", "收起悬浮弹窗: \(deviceId ?? "all")")
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.20
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
            panel.animator().setFrame(endFrame, display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in
                if self.animationGeneration == expectedGen {
                    panel.orderOut(nil)
                }
            }
        })
    }

    private func computeFrame() -> NSRect {
        let screen: NSScreen?
        switch PopupScreenMode.current {
        case .active:
            screen = NSScreen.main ?? NSScreen.screens.first
        case .primary:
            screen = NSScreen.screens.first ?? NSScreen.main
        case .mouse:
            let mouse = NSEvent.mouseLocation
            screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
                ?? NSScreen.main
                ?? NSScreen.screens.first
        }
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = visible.midX - panelSize.width / 2
        let y = visible.minY + 48
        return NSRect(origin: NSPoint(x: x, y: y), size: panelSize)
    }
}
