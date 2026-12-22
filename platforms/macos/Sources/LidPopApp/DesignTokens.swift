import AppKit
import CoreGraphics
import LidPopFFI
import SwiftUI

/// 全局动效物理参数 Token（Spring-First 设计规范）
enum LidPopMotion {
    /// 开盖弹窗整体浮现
    static let springEntrance = Animation.spring(response: 0.48, dampingFraction: 0.80)
    /// 降噪分段滑块、盒盖掀开、设备卡片展开
    static let springSnappy = Animation.spring(response: 0.34, dampingFraction: 0.72)
    /// 弹窗超时或手动关闭收起
    static let easeExit = Animation.easeIn(duration: 0.22)
    /// 实时 RSSI 信号条阻尼
    static let easeDampingFast = Animation.easeOut(duration: 0.30)
    /// 电量环进度条绘制
    static let easeDampingRing = Animation.easeOut(duration: 0.55)
}

/// 语义色彩系统
enum LidPopPalette {
    /// 主动降噪靛蓝 (#6366F1)
    static let ancIndigo = Color(red: 0.388, green: 0.400, blue: 0.945)
    /// 通透模式青蓝 (#06B6D4)
    static let transparencyCyan = Color(red: 0.024, green: 0.714, blue: 0.831)
    /// 自适应模式蓝 (#3B82F6)
    static let adaptiveBlue = Color(red: 0.231, green: 0.510, blue: 0.965)
    /// 关闭模式中性银灰 (#94A3B8)
    static let offSlate = Color(red: 0.580, green: 0.639, blue: 0.722)

    /// 电量三档语义色（翡翠绿 #22C55E / 暖橙 #F59E0B / 警示红 #EF4444）
    static let batteryGreen = Color(red: 0.133, green: 0.773, blue: 0.369)
    static let batteryAmber = Color(red: 0.961, green: 0.620, blue: 0.043)
    static let batteryRed = Color(red: 0.937, green: 0.267, blue: 0.267)

    static func batteryColor(percent: UInt8?, charging: Bool) -> Color {
        if charging { return batteryGreen }
        guard let p = percent else { return .secondary.opacity(0.45) }
        if p <= 20 { return batteryRed }
        if p <= 45 { return batteryAmber }
        return batteryGreen
    }
}

/// 降噪模式统一展示元数据
extension FfiAncMode {
    var displayTitle: String {
        switch self {
        case .off: return L10n.t("anc.off.title")
        case .noiseCancellation: return L10n.t("anc.nc.title")
        case .transparency: return L10n.t("anc.transparency.title")
        case .adaptive: return L10n.t("anc.adaptive.title")
        case .custom(let name): return name
        }
    }

    var subtitle: String {
        switch self {
        case .off: return L10n.t("anc.off.subtitle")
        case .noiseCancellation: return L10n.t("anc.nc.subtitle")
        case .transparency: return L10n.t("anc.transparency.subtitle")
        case .adaptive: return L10n.t("anc.adaptive.subtitle")
        case .custom(let name): return L10n.f("anc.custom.subtitle", name)
        }
    }

    var symbolName: String {
        switch self {
        case .off: return "speaker.slash"
        case .noiseCancellation: return "shield.lefthalf.filled"
        case .transparency: return "ear"
        case .adaptive: return "sparkles"
        case .custom: return "slider.horizontal.3"
        }
    }

    var accentColor: Color {
        switch self {
        case .off: return LidPopPalette.offSlate
        case .noiseCancellation: return LidPopPalette.ancIndigo
        case .transparency: return LidPopPalette.transparencyCyan
        case .adaptive: return LidPopPalette.adaptiveBlue
        case .custom: return .accentColor
        }
    }
}

/// macOS 原生毛玻璃材质封装
struct VisualEffectBlur: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

/// 4 格动态信号强度柱
struct SignalStrengthBars: View {
    let rssi: Int16?

    private var activeBars: Int {
        guard let rssi else { return 0 }
        if rssi >= -48 { return 4 }
        if rssi >= -58 { return 3 }
        if rssi >= -68 { return 2 }
        return 1
    }

    private var tint: Color {
        switch activeBars {
        case 4: return LidPopPalette.batteryGreen
        case 3: return .accentColor
        case 2: return LidPopPalette.batteryAmber
        default: return .secondary
        }
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 1.5) {
            ForEach(0..<4, id: \.self) { idx in
                RoundedRectangle(cornerRadius: 0.75, style: .continuous)
                    .fill(idx < activeBars ? tint : Color.primary.opacity(0.18))
                    .frame(width: 2.2, height: CGFloat(4 + idx * 2))
            }
        }
        .animation(LidPopMotion.easeDampingFast, value: activeBars)
    }
}

/// 零闪烁弹性滑动降噪分段胶囊（弹窗与菜单栏共用）
struct AncSegmentedControl: View {
    let modes: [FfiAncMode]
    let activeMode: FfiAncMode?
    let isSwitching: Bool
    var compact: Bool = false
    let onSelect: (FfiAncMode) -> Void

    @Namespace private var thumbNS

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(modes.enumerated()), id: \.offset) { _, mode in
                let isSelected = activeMode == mode
                Button {
                    onSelect(mode)
                } label: {
                    HStack(spacing: compact ? 4 : 5) {
                        Image(systemName: mode.symbolName)
                            .font(.system(size: compact ? 10 : 11, weight: .medium))
                        Text(mode.displayTitle)
                            .font(.system(size: compact ? 11.5 : 12, weight: isSelected ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, compact ? 5.5 : 7.5)
                    .contentShape(Rectangle())
                    .foregroundStyle(isSelected ? mode.accentColor : Color.secondary)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: compact ? 8 : 10, style: .continuous)
                                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.92))
                                .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
                                .matchedGeometryEffect(id: "ancThumb", in: thumbNS)
                        }
                    }
                }
                .buttonStyle(.plain)
            }

            if isSwitching {
                ProgressView()
                    .controlSize(.mini)
                    .padding(.horizontal, 6)
            }
        }
        .padding(3)
        .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: compact ? 11 : 13, style: .continuous))
        .animation(LidPopMotion.springSnappy, value: activeMode)
        .modifier(FocusRingHiddenModifier())
    }
}

/// 将协议档位标签（balanced / mild / deep）转换为本地化文案
enum AncLevelHelper {
    static func localizedTitle(for label: String) -> String {
        switch label {
        case "mild": return L10n.t("anc.level.mild")
        case "balanced": return L10n.t("anc.level.balanced")
        case "deep": return L10n.t("anc.level.deep")
        default: return label
        }
    }

    /// 按「轻度 / 均衡 / 深度」的直观强弱顺序排列档位，同时保留协议索引（level 值）
    static func orderedDiscreteLevels(from labels: [String]) -> [(level: UInt8, label: String, title: String)] {
        let sortWeight: [String: Int] = ["mild": 0, "balanced": 1, "deep": 2]
        return labels.enumerated()
            .map { (level: UInt8($0.offset), label: $0.element, title: localizedTitle(for: $0.element)) }
            .sorted { a, b in
                let wa = sortWeight[a.label] ?? (10 + Int(a.level))
                let wb = sortWeight[b.label] ?? (10 + Int(b.level))
                return wa < wb
            }
    }

    static func titleForLevel(_ level: UInt8?, in capability: FfiModeCapability?) -> String? {
        guard let level,
              case .discrete(let labels) = capability?.level,
              Int(level) < labels.count else {
            return nil
        }
        return localizedTitle(for: labels[Int(level)])
    }
}

/// 降噪模式下的档位与自适应子选项切换条（仅依据 ModeCapability 渲染，不包含品牌分支）
struct AncLevelControl: View {
    let capability: FfiModeCapability
    let activeLevel: UInt8?
    let activeToggles: [String]
    let isSwitching: Bool
    var compact: Bool = false
    let onSelectLevel: (UInt8, String) -> Void
    let onSelectAutoNoise: () -> Void

    private var discreteLevels: [(level: UInt8, label: String, title: String)] {
        guard case .discrete(let labels) = capability.level else { return [] }
        return AncLevelHelper.orderedDiscreteLevels(from: labels)
    }

    private var hasAutoNoise: Bool {
        capability.subToggles.contains("auto_noise")
    }

    private var isAutoSelected: Bool {
        activeToggles.contains("auto_noise")
    }

    var body: some View {
        if !discreteLevels.isEmpty || hasAutoNoise {
            HStack(spacing: compact ? 4 : 5) {
                ForEach(discreteLevels, id: \.level) { item in
                    let isSelected = !isAutoSelected && activeLevel == item.level
                    Button {
                        onSelectLevel(item.level, item.title)
                    } label: {
                        Text(item.title)
                            .font(.system(size: compact ? 10.5 : 11, weight: isSelected ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, compact ? 4 : 5)
                            .foregroundStyle(isSelected ? LidPopPalette.ancIndigo : Color.secondary)
                            .background {
                                if isSelected {
                                    Capsule(style: .continuous)
                                        .fill(LidPopPalette.ancIndigo.opacity(0.14))
                                        .overlay(
                                            Capsule(style: .continuous)
                                                .strokeBorder(LidPopPalette.ancIndigo.opacity(0.32), lineWidth: 0.6)
                                        )
                                } else {
                                    Capsule(style: .continuous)
                                        .fill(Color.primary.opacity(0.045))
                                }
                            }
                            .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isSwitching)
                }

                if hasAutoNoise {
                    let adaptiveTitle = L10n.t("anc.level.adaptive")
                    Button {
                        onSelectAutoNoise()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "sparkles")
                                .font(.system(size: compact ? 9 : 9.5, weight: .medium))
                            Text(adaptiveTitle)
                                .font(.system(size: compact ? 10.5 : 11, weight: isAutoSelected ? .semibold : .regular))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, compact ? 4 : 5)
                        .foregroundStyle(isAutoSelected ? LidPopPalette.adaptiveBlue : Color.secondary)
                        .background {
                            if isAutoSelected {
                                Capsule(style: .continuous)
                                    .fill(LidPopPalette.adaptiveBlue.opacity(0.15))
                                    .overlay(
                                        Capsule(style: .continuous)
                                            .strokeBorder(LidPopPalette.adaptiveBlue.opacity(0.35), lineWidth: 0.6)
                                    )
                            } else {
                                Capsule(style: .continuous)
                                    .fill(Color.primary.opacity(0.045))
                            }
                        }
                        .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isSwitching)
                }
            }
            .animation(LidPopMotion.springSnappy, value: isAutoSelected)
            .animation(LidPopMotion.springSnappy, value: activeLevel)
            .modifier(FocusRingHiddenModifier())
        }
    }
}

/// 隐藏 macOS 按钮自动获得的系统蓝色焦点框（macOS 14+ 原生禁用）
struct FocusRingHiddenModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) {
            content.focusEffectDisabled()
        } else {
            content
        }
    }
}

/// macOS 14+ SF Symbols 替换动效兼容包装
struct SymbolReplaceModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) {
            content.contentTransition(.symbolEffect(.replace))
        } else {
            content
        }
    }
}

/// macOS 14+ 数字滚动过渡兼容包装
struct NumericContentModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) {
            content.contentTransition(.numericText())
        } else {
            content
        }
    }
}

/// P0 演示与全屏防打扰检测：检查镜像投屏或前台应用是否处于全屏演示状态
enum PresentationGuard {
    static func isScreenCaptured() -> Bool {
        // 1. 检测是否处于镜像投屏状态
        var displayCount: UInt32 = 0
        if CGGetOnlineDisplayList(0, nil, &displayCount) == .success, displayCount > 0 {
            var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
            if CGGetOnlineDisplayList(displayCount, &displays, &displayCount) == .success {
                if displays.prefix(Int(displayCount)).contains(where: { CGDisplayIsInMirrorSet($0) != 0 }) {
                    return true
                }
            }
        }

        // 2. 检测前台活跃应用是否占满整个屏幕（如全屏 Keynote / 演示 / 全屏观影）
        guard let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let screenFrames = NSScreen.screens.map(\.frame)
        for info in windowList {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  pid == frontPid,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }
            if screenFrames.contains(where: { abs(rect.width - $0.width) <= 2 && abs(rect.height - $0.height) <= 2 }) {
                return true
            }
        }
        return false
    }
}

/// 菜单栏图标显示风格偏好
enum MenuBarDisplayStyle: String, CaseIterable, Identifiable {
    case iconAndBattery
    case iconOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .iconAndBattery: return L10n.t("settings.menubar_style.icon_and_battery")
        case .iconOnly: return L10n.t("settings.menubar_style.icon_only")
        }
    }

    private static let defaultsKey = "lidpop.menuBarDisplayStyle"

    static var current: MenuBarDisplayStyle {
        get {
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let style = MenuBarDisplayStyle(rawValue: raw) else {
                return .iconAndBattery
            }
            return style
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }
}

/// 应用内动效偏好（支持忽略系统级减弱动态效果，保持弹窗 3D 动效独立开启）
enum MotionPreference: String, CaseIterable, Identifiable {
    case alwaysEnabled
    case followSystem

    var id: String { rawValue }

    var title: String {
        switch self {
        case .alwaysEnabled: return L10n.t("settings.motion.always_enabled")
        case .followSystem: return L10n.t("settings.motion.follow_system")
        }
    }

    func shouldReduceMotion(systemReduceMotion: Bool) -> Bool {
        switch self {
        case .alwaysEnabled: return false
        case .followSystem: return systemReduceMotion
        }
    }

    private static let defaultsKey = "lidpop.motionPreference"

    static var current: MotionPreference {
        get {
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let pref = MotionPreference(rawValue: raw) else {
                return .alwaysEnabled
            }
            return pref
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }
}
