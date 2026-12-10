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

/// 独立的倒计时状态源：把 50ms 频率的进度刷新隔离在进度条和提示文案内，避免冲击 3D 主舞台动画事务
@MainActor
final class PopupCountdownModel: ObservableObject {
    @Published var isHovered: Bool = false
    @Published var remainingProgress: Double = 1.0
    @Published var remainingSeconds: Int = 6

    private var totalDuration: TimeInterval = 6.0
    private var remainingTime: TimeInterval = 6.0
    private var countdownTimer: Timer?
    private var onTimeout: ((String) -> Void)?
    private var activeDeviceId: String = ""

    func start(deviceId: String, autoDismissSecs: Int, onTimeout: @escaping (String) -> Void) {
        self.activeDeviceId = deviceId
        self.totalDuration = TimeInterval(max(2, autoDismissSecs))
        self.remainingTime = self.totalDuration
        self.remainingProgress = 1.0
        self.remainingSeconds = Int(ceil(self.totalDuration))
        self.isHovered = false
        self.onTimeout = onTimeout
        startTimer()
    }

    func stop() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        isHovered = false
        onTimeout = nil
    }

    private func startTimer() {
        countdownTimer?.invalidate()
        let tickInterval: TimeInterval = 0.05
        countdownTimer = Timer.scheduledTimer(withTimeInterval: tickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // 鼠标悬停在弹窗区域内时冻结倒计时
                if self.isHovered { return }
                self.remainingTime = max(0, self.remainingTime - tickInterval)
                self.remainingProgress = self.totalDuration > 0 ? (self.remainingTime / self.totalDuration) : 0
                self.remainingSeconds = max(0, Int(ceil(self.remainingTime)))
                if self.remainingTime <= 0.01 {
                    let targetId = self.activeDeviceId
                    let cb = self.onTimeout
                    self.countdownTimer?.invalidate()
                    self.countdownTimer = nil
                    cb?(targetId)
                }
            }
        }
    }
}

/// 弹窗低频状态源：仅在设备属性变化或全新弹出时变更，保持主舞台与控件动画顺滑
@MainActor
final class ActivePopupModel: ObservableObject {
    @Published var device: FfiHeadphoneState
    @Published var isPresented: Bool = false
    /// 每次全新弹出递增，用于触发 0–1100ms 3D 开盖动画（设备字段刷新不递增）
    @Published var appearanceToken: Int = 0
    @Published var isHoveredForParallax: Bool = false
    /// 归一化悬停坐标 [-0.5, 0.5]，用于驱动 3D 视差倾斜与镜面高光
    @Published var hoverNormalizedPoint: CGPoint = .zero
    /// 仅用于无真实设备时的纯预览模拟输出切换体验
    @Published var previewIsDefaultOutput: Bool = true

    let countdown = PopupCountdownModel()

    init(device: FfiHeadphoneState) {
        self.device = device
    }

    func prepareForShow(device: FfiHeadphoneState) {
        self.device = device
        self.isPresented = false
        self.isHoveredForParallax = false
        self.hoverNormalizedPoint = .zero
    }

    func beginPresentation(device: FfiHeadphoneState? = nil, autoDismissSecs: Int, onTimeout: @escaping (String) -> Void) {
        if let device {
            self.device = device
        }
        self.isPresented = true
        self.appearanceToken &+= 1
        countdown.start(deviceId: self.device.id, autoDismissSecs: autoDismissSecs, onTimeout: onTimeout)
    }

    func updateDevice(_ newDevice: FfiHeadphoneState) {
        self.device = newDevice
    }

    func stopAndHide() {
        countdown.stop()
        isPresented = false
        isHoveredForParallax = false
        hoverNormalizedPoint = .zero
    }
}

/// 支持非激活面板鼠标悬停与坐标追踪的毛玻璃底板
final class TrackingVisualEffectView: NSVisualEffectView {
    var onHoverChanged: ((Bool) -> Void)?
    var onMouseMoved: ((CGPoint) -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let options: NSTrackingArea.Options = [
            .mouseEnteredAndExited,
            .mouseMoved,
            .activeAlways,
            .inVisibleRect
        ]
        let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
        updateNormalizedPoint(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        updateNormalizedPoint(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
        onMouseMoved?(.zero)
    }

    private func updateNormalizedPoint(with event: NSEvent) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let loc = convert(event.locationInWindow, from: nil)
        let nx = max(-0.5, min(0.5, (loc.x / bounds.width) - 0.5))
        // AppKit 坐标原点在左下，转换为上正下负的视图归一化坐标
        let ny = max(-0.5, min(0.5, 0.5 - (loc.y / bounds.height)))
        onMouseMoved?(CGPoint(x: nx, y: ny))
    }
}

/// 弹窗外观常量，毛玻璃蒙版和 SwiftUI 卡片裁剪共用，避免两边圆角对不上
enum LidPopPopup {
    static let cornerRadius: CGFloat = 28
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
    private var popupModel: ActivePopupModel?
    private weak var boundState: AppState?
    private var currentDeviceId: String?
    private var isDismissing: Bool = false
    /// 动画代际号，防止旧 dismiss 动画回调把刚弹出的新窗口 orderOut
    private var animationGeneration: UInt64 = 0

    private let panelWidth: CGFloat = 344

    func show(device: FfiHeadphoneState, state: AppState, autoDismissSecs: Int = 6) {
        boundState = state
        isDismissing = false

        if currentDeviceId == device.id, let panel, panel.isVisible, let model = popupModel {
            LidPopLogger.debug("UI", "弹窗已在显示，重置倒计时: \(device.name)")
            model.beginPresentation(device: device, autoDismissSecs: autoDismissSecs) { [weak self] devId in
                self?.handleLocalTimeout(deviceId: devId)
            }
            adjustPanelHeightIfNeeded(animated: true)
            return
        }

        let model: ActivePopupModel
        if let existingModel = popupModel {
            model = existingModel
        } else {
            model = ActivePopupModel(device: device)
            popupModel = model
        }

        // 先准备设备数据但保持 isPresented = false，等窗口上屏后再在下一帧触发 3D 开盖动画
        model.prepareForShow(device: device)

        let p: FloatingPopupPanel
        if let existingPanel = panel {
            p = existingPanel
        } else {
            let initialRect = NSRect(x: 0, y: 0, width: panelWidth, height: 430)
            p = FloatingPopupPanel(
                contentRect: initialRect,
                styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.isMovableByWindowBackground = true

            // 系统级毛玻璃底板 + 悬停追踪。
            // behindWindow 的模糊由系统在窗口层合成，layer.cornerRadius 裁不干净，边角会漏出方形底色，
            // 必须用 maskImage 裁；圆角样式要和 SwiftUI 卡片的 clipShape 保持一致（都用圆弧）
            let blur = TrackingVisualEffectView(frame: initialRect)
            blur.material = .hudWindow
            blur.blendingMode = .behindWindow
            blur.state = .active
            blur.maskImage = Self.roundedMaskImage(radius: LidPopPopup.cornerRadius)
            blur.autoresizingMask = [.width, .height]
            blur.onHoverChanged = { [weak model] hovered in
                Task { @MainActor in
                    model?.countdown.isHovered = hovered
                    model?.isHoveredForParallax = hovered
                }
            }
            blur.onMouseMoved = { [weak model] point in
                Task { @MainActor in
                    model?.hoverNormalizedPoint = point
                }
            }

            let rootView = PopupCardView(model: model, state: state)
            let host = NSHostingView(rootView: rootView)
            host.frame = blur.bounds
            host.autoresizingMask = [.width, .height]
            blur.addSubview(host)

            p.contentView = blur
            self.panel = p
            self.hostingView = host
        }

        // 计算贴合当前内容的理想高度
        let targetFrame = computeFrame(height: measuredContentHeight())
        let reduceMotion = MotionPreference.current.shouldReduceMotion(
            systemReduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
        let startFrame = NSRect(
            x: targetFrame.origin.x,
            y: targetFrame.origin.y - (reduceMotion ? 0 : 24),
            width: targetFrame.width,
            height: targetFrame.height
        )

        animationGeneration += 1
        let expectedGen = animationGeneration
        currentDeviceId = device.id
        p.setFrame(startFrame, display: true)
        p.alphaValue = 0
        // 关键：只 orderFrontRegardless，绝不 activate 应用，避免切走全屏
        p.orderFrontRegardless()
        LidPopLogger.info("UI", "显示悬浮弹窗: \(device.name) frame=\(Int(targetFrame.origin.x)),\(Int(targetFrame.origin.y))")

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = reduceMotion ? 0.15 : 0.24
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            p.animator().setFrame(targetFrame, display: true)
            p.animator().alphaValue = 1
        } completionHandler: {
            Task { @MainActor in p.invalidateShadow() }
        }

        // 窗口已上屏并开始淡入（60ms 后）再触发 3D 开盖时间轴与倒计时，确保用户完整看到掀盖与耳机升起
        // 不再传入 60ms 前捕获的旧 device，避免覆盖期间实时广播到达的最新电量等状态
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self, weak model] in
            guard let self, let model, self.animationGeneration == expectedGen else { return }
            model.beginPresentation(device: nil, autoDismissSecs: autoDismissSecs) { [weak self] devId in
                self?.handleLocalTimeout(deviceId: devId)
            }
        }
    }

    func update(device: FfiHeadphoneState, state: AppState) {
        guard currentDeviceId == device.id, let panel, panel.isVisible, let model = popupModel else { return }
        model.updateDevice(device)
        adjustPanelHeightIfNeeded(animated: true)
    }

    func updatePreviewNoiseMode(_ mode: FfiAncMode) {
        guard let model = popupModel else { return }
        var d = model.device
        d.noiseControl = FfiNoiseControlState(mode: mode, level: nil, activeToggles: [])
        model.updateDevice(d)
    }

    func togglePreviewOutput() {
        popupModel?.previewIsDefaultOutput.toggle()
    }

    func shouldDeferTimeoutDismiss(for deviceId: String) -> Bool {
        guard currentDeviceId == deviceId,
              let panel, panel.isVisible,
              let model = popupModel else {
            return false
        }
        return model.countdown.isHovered || model.countdown.remainingProgress > 0.02
    }

    func dismiss(deviceId: String?) {
        guard let panel, panel.isVisible, !isDismissing else {
            LidPopLogger.debug("UI", "收起请求被忽略（窗口不可见或正在收起）: \(deviceId ?? "all")")
            return
        }
        if let deviceId, let cur = currentDeviceId, deviceId != cur {
            LidPopLogger.debug("UI", "收起请求被忽略（不是当前弹窗设备）: 请求=\(deviceId) 当前=\(cur)")
            return
        }
        isDismissing = true
        let reduceMotion = MotionPreference.current.shouldReduceMotion(
            systemReduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
        let endFrame = NSRect(
            x: panel.frame.origin.x,
            y: panel.frame.origin.y - (reduceMotion ? 0 : 14),
            width: panel.frame.width,
            height: panel.frame.height
        )
        animationGeneration += 1
        let expectedGen = animationGeneration
        currentDeviceId = nil
        LidPopLogger.info("UI", "收起悬浮弹窗: \(deviceId ?? "all")")

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = reduceMotion ? 0.15 : 0.22
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
            panel.animator().setFrame(endFrame, display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in
                if self.animationGeneration == expectedGen {
                    panel.orderOut(nil)
                    self.popupModel?.stopAndHide()
                    self.isDismissing = false
                }
            }
        })
    }

    /// 可拉伸的圆角蒙版：四角固定，中间区域随窗口尺寸拉伸
    private static func roundedMaskImage(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    private func handleLocalTimeout(deviceId: String) {
        boundState?.dismissActivePopup(deviceId: deviceId)
    }

    private func measuredContentHeight() -> CGFloat {
        hostingView?.layoutSubtreeIfNeeded()
        let raw = hostingView?.fittingSize.height ?? 430
        return min(540, max(340, ceil(raw)))
    }

    private func adjustPanelHeightIfNeeded(animated: Bool) {
        guard let panel, panel.isVisible else { return }
        let nextHeight = measuredContentHeight()
        guard abs(panel.frame.height - nextHeight) > 4 else { return }
        let nextFrame = computeFrame(height: nextHeight)
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                panel.animator().setFrame(nextFrame, display: true)
            } completionHandler: {
                Task { @MainActor in panel.invalidateShadow() }
            }
        } else {
            panel.setFrame(nextFrame, display: true)
            panel.invalidateShadow()
        }
    }

    private func computeFrame(height: CGFloat) -> NSRect {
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
        let x = visible.midX - panelWidth / 2
        let y = visible.minY + 48
        return NSRect(origin: NSPoint(x: x, y: y), size: NSSize(width: panelWidth, height: height))
    }
}
