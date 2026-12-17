import AppKit
import LidPopFFI
import SwiftUI

@MainActor
final class SettingsWindowController {
    private var window: NSWindow?

    func show(state: AppState) {
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = SettingsView(state: state, onClose: { [weak self] in
            self?.window?.close()
        })
        let host = NSHostingController(rootView: view)
        let w = NSWindow(contentViewController: host)
        w.title = L10n.t("settings.window.title")
        w.styleMask = [.titled, .closable, .miniaturizable]
        w.center()
        w.isReleasedWhenClosed = false
        self.window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 切换应用语言后即时更新已打开设置窗口的标题栏
    func updateLocalizedTitle() {
        window?.title = L10n.t("settings.window.title")
    }
}

/// 底部提示栏语义状态（取代依赖中文关键字“失败”判断红色）
private enum SaveBanner: Equatable {
    case idle
    case restoredDefaults
    case launchAtLoginFailed(String)
    case saveFailedInvalidMac

    var isError: Bool {
        switch self {
        case .launchAtLoginFailed, .saveFailedInvalidMac:
            return true
        case .idle, .restoredDefaults:
            return false
        }
    }

    var text: String {
        switch self {
        case .idle:
            return L10n.t("settings.footer.default_hint")
        case .restoredDefaults:
            return L10n.t("settings.footer.restored_defaults")
        case .launchAtLoginFailed(let msg):
            return L10n.f("settings.footer.launch_login_failed", msg)
        case .saveFailedInvalidMac:
            return L10n.t("settings.footer.save_failed_mac")
        }
    }
}

struct SettingsView: View {
    @ObservedObject var state: AppState
    /// 保存成功后关闭设置窗口，由窗口控制器传入
    let onClose: () -> Void

    @State private var fastRssi: Int = -46
    @State private var normalRssi: Int = -56
    @State private var windowPackets: Int = 3
    @State private var windowMaxMs: Int = 2500
    @State private var dismissSecs: Int = 6
    @State private var cooldownSecs: Int = 25
    @State private var absenceSecs: Int = 7
    @State private var hostMac: String = ""
    @State private var saveBanner: SaveBanner = .idle

    @State private var screenMode: PopupScreenMode = PopupScreenMode.current
    @State private var isMonitorPaused: Bool = false
    @State private var frozenSnapshot: [FfiHeadphoneState] = []

    @State private var selectedNearbyId: String = ""
    @State private var selectedPairedAddr: String = ""

    private var monitoredDevices: [FfiHeadphoneState] {
        isMonitorPaused ? frozenSnapshot : state.sortedNearbyDevices
    }

    var body: some View {
        let _ = state.appLanguage
        VStack(alignment: .leading, spacing: 14) {
            // 上半区：实时附近信号监测（分区可视化）
            signalMonitorCard

            // 下半区：双栏卡片化参数布局（使左右两张卡片等高对齐）
            HStack(alignment: .top, spacing: 14) {
                thresholdPolicyCard
                rhythmAndDisplayCard
            }
            .fixedSize(horizontal: false, vertical: true)

            // 轻量偏好与管理入口行
            preferencesStrip

            Spacer(minLength: 0)

            // 底部常驻操作栏
            HStack(spacing: 12) {
                launchAtLoginToggle

                Text(saveBanner.text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(saveBanner.isError ? LidPopPalette.batteryRed : .secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button(L10n.t("settings.footer.restore_defaults")) {
                    fastRssi = -46
                    normalRssi = -56
                    windowPackets = 3
                    windowMaxMs = 2500
                    dismissSecs = 6
                    cooldownSecs = 25
                    absenceSecs = 7
                    saveBanner = .restoredDefaults
                }
                .controlSize(.regular)
                .fixedSize()

                Button(L10n.t("common.save")) {
                    // 失败时留在窗口里，让底部红字提示能被看到
                    if saveToRuntime() {
                        onClose()
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .fixedSize()
            }
            .modifier(FocusRingHiddenModifier())
        }
        .padding(18)
        // 高度交给内容决定，增删一行设置项窗口会跟着变，不会留空白
        .frame(width: 720)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            state.refreshLaunchAtLogin()
            loadFromRuntime()
            screenMode = PopupScreenMode.current
            state.refreshBindings()
            applyPreselectedNearby()
        }
        .onChange(of: state.preselectedNearbyIdForBinding) { _ in
            applyPreselectedNearby()
        }
        .sheet(isPresented: $state.showDeviceManagerSheet) {
            DeviceManagerSheet(
                state: state,
                selectedNearbyId: $selectedNearbyId,
                selectedPairedAddr: $selectedPairedAddr
            )
        }
    }

    // MARK: - 上半区：实时附近信号监测（分区可视化）

    private var signalMonitorCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(isMonitorPaused ? LidPopPalette.batteryAmber : LidPopPalette.batteryGreen)
                            .frame(width: 7, height: 7)
                        Text(L10n.t("settings.monitor.title"))
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                    }
                    Text(L10n.t("settings.monitor.subtitle"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                HStack(spacing: 10) {
                    Label(L10n.f("settings.monitor.fast_badge", fastRssi), systemImage: "circle.fill")
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(LidPopPalette.batteryGreen)
                        .lineLimit(1)
                        .fixedSize()
                    Label(L10n.f("settings.monitor.normal_badge", normalRssi), systemImage: "circle.fill")
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                        .fixedSize()
                }

                Button(isMonitorPaused ? L10n.t("settings.monitor.resume") : L10n.t("settings.monitor.pause")) {
                    if !isMonitorPaused {
                        frozenSnapshot = state.sortedNearbyDevices
                    }
                    isMonitorPaused.toggle()
                }
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .buttonStyle(.plain)
            }

            if monitoredDevices.isEmpty {
                VStack(spacing: 4) {
                    Text(L10n.t("settings.monitor.empty.title"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(L10n.t("settings.monitor.empty.subtitle"))
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 112)
            } else {
                ScrollView {
                    VStack(spacing: 7) {
                        ForEach(monitoredDevices, id: \.id) { dev in
                            let rssi = Int(dev.rssi ?? -100)
                            let zone = zoneMeta(for: rssi)
                            HStack(spacing: 10) {
                                Text(dev.name)
                                    .font(.system(size: 12, weight: .medium))
                                    .frame(width: 160, alignment: .leading)
                                    .lineLimit(1)

                                // 信号条 + 两条阈值参考竖线
                                SignalZoneBar(
                                    rssi: rssi,
                                    fastRssi: fastRssi,
                                    normalRssi: normalRssi,
                                    barColor: zone.color
                                )

                                Text(zone.label)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(zone.color)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(zone.color.opacity(0.14), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                    .frame(minWidth: 52)

                                Text("\(rssi) dBm")
                                    .font(.system(size: 11.5).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 56, alignment: .trailing)
                            }
                        }
                    }
                    .padding(.trailing, 10)
                }
                .frame(height: 116)
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .modifier(FocusRingHiddenModifier())
    }

    // MARK: - 下半区左卡：信号阈值与确认策略

    private var thresholdPolicyCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(L10n.t("settings.policy.title"))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(L10n.t("settings.policy.fast_rssi"))
                        .font(.system(size: 12))
                    Spacer()
                    Text("\(fastRssi) dBm")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(LidPopPalette.batteryGreen)
                }
                Slider(
                    value: Binding(
                        get: { Double(fastRssi) },
                        set: { newVal in
                            let v = Int(newVal)
                            fastRssi = v
                            if normalRssi > v { normalRssi = v }
                        }
                    ),
                    in: -80 ... -20,
                    step: 1
                )
                .tint(LidPopPalette.batteryGreen)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(L10n.t("settings.policy.normal_rssi"))
                        .font(.system(size: 12))
                    Spacer()
                    Text("\(normalRssi) dBm")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                }
                Slider(
                    value: Binding(
                        get: { Double(normalRssi) },
                        set: { newVal in
                            let v = Int(newVal)
                            normalRssi = v
                            if fastRssi < v { fastRssi = v }
                        }
                    ),
                    in: -90 ... -30,
                    step: 1
                )
            }

            Divider().opacity(0.5)

            CompactStepperRow(
                title: L10n.t("settings.policy.window_packets"),
                valueText: L10n.f("settings.policy.window_packets_value", windowPackets),
                canDecrement: windowPackets > 1,
                canIncrement: windowPackets < 10,
                onDecrement: { windowPackets = max(1, windowPackets - 1) },
                onIncrement: { windowPackets = min(10, windowPackets + 1) }
            )

            CompactStepperRow(
                title: L10n.t("settings.policy.window_max_ms"),
                valueText: "\(windowMaxMs) ms",
                canDecrement: windowMaxMs > 500,
                canIncrement: windowMaxMs < 10000,
                onDecrement: { windowMaxMs = max(500, windowMaxMs - 250) },
                onIncrement: { windowMaxMs = min(10000, windowMaxMs + 250) }
            )
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .modifier(FocusRingHiddenModifier())
    }

    // MARK: - 下半区右卡：弹窗节奏与显示偏好

    private var rhythmAndDisplayCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(L10n.t("settings.rhythm.title"))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)

            CompactStepperRow(
                title: L10n.t("settings.rhythm.auto_dismiss"),
                valueText: L10n.f("settings.rhythm.seconds_value", dismissSecs),
                canDecrement: dismissSecs > 2,
                canIncrement: dismissSecs < 30,
                onDecrement: { dismissSecs = max(2, dismissSecs - 1) },
                onIncrement: { dismissSecs = min(30, dismissSecs + 1) }
            )

            CompactStepperRow(
                title: L10n.t("settings.rhythm.cooldown"),
                valueText: L10n.f("settings.rhythm.seconds_value", cooldownSecs),
                canDecrement: cooldownSecs > 5,
                canIncrement: cooldownSecs < 120,
                onDecrement: { cooldownSecs = max(5, cooldownSecs - 1) },
                onIncrement: { cooldownSecs = min(120, cooldownSecs + 1) }
            )

            CompactStepperRow(
                title: L10n.t("settings.rhythm.absence"),
                valueText: L10n.f("settings.rhythm.seconds_value", absenceSecs),
                canDecrement: absenceSecs > 3,
                canIncrement: absenceSecs < 30,
                onDecrement: { absenceSecs = max(3, absenceSecs - 1) },
                onIncrement: { absenceSecs = min(30, absenceSecs + 1) }
            )

            Divider().opacity(0.5)

            HStack {
                Text(L10n.t("settings.rhythm.screen"))
                    .font(.system(size: 12))
                Spacer()
                Picker("", selection: $screenMode) {
                    ForEach(PopupScreenMode.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .labelsHidden()
                .frame(width: 164)
                .onChange(of: screenMode) { newMode in
                    PopupScreenMode.current = newMode
                }
            }

            HStack {
                Text(L10n.t("settings.rhythm.host_mac"))
                    .font(.system(size: 12))
                Spacer()
                TextField(L10n.t("settings.rhythm.host_mac.placeholder"), text: $hostMac)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5).monospaced())
                    .frame(width: 164)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .modifier(FocusRingHiddenModifier())
    }

    // MARK: - 轻量偏好与管理入口行

    private var preferencesStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                HStack(spacing: 5) {
                    Text(L10n.t("settings.prefs.menu_bar"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Picker(
                        "",
                        selection: Binding(
                            get: { state.menuBarDisplayStyle },
                            set: { state.setMenuBarDisplayStyle($0) }
                        )
                    ) {
                        ForEach(MenuBarDisplayStyle.allCases) { style in
                            Text(style.title).tag(style)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }

                HStack(spacing: 5) {
                    Text(L10n.t("settings.prefs.motion"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Picker(
                        "",
                        selection: Binding(
                            get: { state.motionPreference },
                            set: { state.setMotionPreference($0) }
                        )
                    ) {
                        ForEach(MotionPreference.allCases) { pref in
                            Text(pref.title).tag(pref)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }

                HStack(spacing: 5) {
                    Text(L10n.t("language.label"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Picker(
                        "",
                        selection: Binding(
                            get: { state.appLanguage },
                            set: { state.setAppLanguage($0) }
                        )
                    ) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.displayTitle).tag(lang)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }

                Spacer(minLength: 0)
            }

            HStack(spacing: 12) {
                Toggle(
                    L10n.t("settings.prefs.quiet_presentation"),
                    isOn: Binding(
                        get: { state.quietDuringPresentation },
                        set: { state.setQuietDuringPresentation($0) }
                    )
                )
                .font(.system(size: 11.5))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .toggleStyle(.checkbox)

                Spacer(minLength: 4)

                let managerCount = state.bindings.count + state.ignoredDeviceIds.count + state.heroProfileOverrides.count
                Button {
                    state.showDeviceManagerSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "link")
                        Text(
                            managerCount > 0
                                ? L10n.f("settings.prefs.device_manager_count", managerCount)
                                : L10n.t("settings.prefs.device_manager")
                        )
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .modifier(FocusRingHiddenModifier())
    }

    // MARK: - 开机自启

    /// 立即生效，不走「保存」；失败信息复用底部提示（通过 SaveBanner 语义判断红色）
    private var launchAtLoginToggle: some View {
        HStack(spacing: 4) {
            Toggle(
                L10n.t("settings.launch_at_login"),
                isOn: Binding(
                    get: { state.launchAtLoginStatus != .disabled },
                    set: { enabled in
                        if let message = state.setLaunchAtLogin(enabled) {
                            saveBanner = .launchAtLoginFailed(message)
                        } else {
                            saveBanner = .idle
                        }
                    }
                )
            )
            .font(.system(size: 11.5))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .toggleStyle(.checkbox)

            if state.launchAtLoginStatus == .requiresApproval {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .help(L10n.t("settings.launch_at_login.approval_help"))
            }
        }
    }

    // MARK: - 辅助逻辑

    private func zoneMeta(for rssi: Int) -> (label: String, color: Color) {
        if rssi >= fastRssi {
            return (L10n.t("settings.monitor.zone.fast"), LidPopPalette.batteryGreen)
        } else if rssi >= normalRssi {
            return (L10n.t("settings.monitor.zone.trigger"), Color.accentColor)
        } else {
            return (L10n.t("settings.monitor.zone.ignore"), Color.secondary)
        }
    }

    private func applyPreselectedNearby() {
        if let id = state.preselectedNearbyIdForBinding, !id.isEmpty {
            selectedNearbyId = id
        }
    }

    private func loadFromRuntime() {
        guard let cfg = state.loadConfig() else { return }
        fastRssi = Int(cfg.proximity.fastTriggerRssiDbm)
        normalRssi = Int(cfg.proximity.normalTriggerRssiDbm)
        windowPackets = Int(cfg.proximity.confirmWindowPackets)
        windowMaxMs = Int(cfg.proximity.confirmWindowMaxMs)
        dismissSecs = Int(cfg.proximity.popupAutoDismissSecs)
        cooldownSecs = Int(cfg.proximity.cooldownSecs)
        absenceSecs = Int(cfg.proximity.absenceResetSecs)
        hostMac = cfg.localHostMac ?? ""
    }

    /// 保存并热更新到近场引擎。成功返回 true，失败返回 false 并在底部提示里写明原因。
    private func saveToRuntime() -> Bool {
        let cfg = FfiAppConfig(
            proximity: FfiProximityConfig(
                fastTriggerRssiDbm: Int16(fastRssi),
                normalTriggerRssiDbm: Int16(normalRssi),
                confirmWindowPackets: UInt8(windowPackets),
                confirmWindowMaxMs: UInt32(windowMaxMs),
                popupAutoDismissSecs: UInt32(dismissSecs),
                cooldownSecs: UInt32(cooldownSecs),
                absenceResetSecs: UInt32(absenceSecs)
            ),
            localHostMac: hostMac.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : hostMac,
            emitDiagnosticPackets: false
        )
        guard state.saveConfig(cfg) else {
            saveBanner = .saveFailedInvalidMac
            return false
        }
        // 成功后窗口会关掉，清空提示，免得下次打开还挂着上一次的状态
        saveBanner = .idle
        return true
    }
}

// MARK: - 可视化信号条（带两条阈值参考竖线）

private struct SignalZoneBar: View {
    let rssi: Int
    let fastRssi: Int
    let normalRssi: Int
    let barColor: Color

    private let minRssi: Double = -85
    private let maxRssi: Double = -30

    private func ratio(for dbm: Int) -> CGFloat {
        let clamped = min(maxRssi, max(minRssi, Double(dbm)))
        return CGFloat((clamped - minRssi) / (maxRssi - minRssi))
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let fillW = max(4, w * ratio(for: rssi))
            let normalX = w * ratio(for: normalRssi)
            let fastX = w * ratio(for: fastRssi)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.08))
                    .frame(height: 6)

                Capsule()
                    .fill(barColor.opacity(0.88))
                    .frame(width: fillW, height: 6)
                    .animation(LidPopMotion.easeDampingFast, value: fillW)
                    .animation(LidPopMotion.easeDampingFast, value: barColor)

                // 普通触发阈值参考竖线（蓝）
                Rectangle()
                    .fill(Color.accentColor.opacity(0.85))
                    .frame(width: 1.5, height: 14)
                    .offset(x: normalX)

                // 快弹阈值参考竖线（绿）
                Rectangle()
                    .fill(LidPopPalette.batteryGreen.opacity(0.90))
                    .frame(width: 1.5, height: 14)
                    .offset(x: fastX)
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: 16)
    }
}

// MARK: - 紧凑型步进器行

private struct CompactStepperRow: View {
    let title: String
    let valueText: String
    let canDecrement: Bool
    let canIncrement: Bool
    let onDecrement: () -> Void
    let onIncrement: () -> Void

    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 12))
            Spacer()
            HStack(spacing: 8) {
                Button(action: onDecrement) {
                    Image(systemName: "minus")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 20, height: 20)
                        .background(Color.primary.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canDecrement)
                .opacity(canDecrement ? 1 : 0.4)

                Text(valueText)
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .frame(minWidth: 64, alignment: .center)

                Button(action: onIncrement) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 20, height: 20)
                        .background(Color.primary.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canIncrement)
                .opacity(canIncrement ? 1 : 0.4)
            }
        }
        .modifier(FocusRingHiddenModifier())
    }
}

// MARK: - 绑定与忽略设备管理 Sheet

private struct DeviceManagerSheet: View {
    @ObservedObject var state: AppState
    @Binding var selectedNearbyId: String
    @Binding var selectedPairedAddr: String
    @Environment(\.dismiss) private var dismiss
    @State private var appearanceDeviceId: String = ""

    private var appearanceDevice: FfiHeadphoneState? {
        state.sortedNearbyDevices.first { $0.id == appearanceDeviceId }
    }

    private func displayName(_ d: FfiHeadphoneState) -> String {
        state.matchedPaired(for: d)?.name ?? d.name
    }

    var body: some View {
        let _ = state.appLanguage
        VStack(alignment: .leading, spacing: 12) {
            // 顶部标题行
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("device_manager.title"))
                        .font(.system(size: 15, weight: .semibold))
                    Text(L10n.t("device_manager.subtitle"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.t("common.done")) {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            // 卡片 1：弹窗皮肤与外观
            appearanceCard

            // 卡片 2：手动绑定设备
            bindingCard

            // 卡片 3：已忽略设备
            ignoredCard
        }
        .padding(18)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .modifier(FocusRingHiddenModifier())
        .onAppear {
            state.reloadSkins()
        }
    }

    // MARK: 卡片 1：弹窗皮肤与外观

    private var appearanceCard: some View {
        managerCard {
            HStack(spacing: 6) {
                Label(L10n.t("device_manager.skin_section.title"), systemImage: "paintbrush.pointed")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Button(L10n.t("device_manager.skin_section.open_folder")) {
                    state.openSkinsDirectory()
                }
                .controlSize(.small)

                Button {
                    state.reloadSkins()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .controlSize(.small)
                .help(L10n.t("device_manager.skin_section.reload.help"))
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(L10n.t("device_manager.skin_section.current_skin"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 82, alignment: .leading)

                    Picker(
                        "",
                        selection: Binding(
                            get: { state.selectedSkinId },
                            set: { state.setSelectedSkin($0) }
                        )
                    ) {
                        ForEach(state.availableSkins) { pack in
                            Text(pack.title).tag(pack.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity)
                }

                if let pack = state.selectedSkinPack {
                    Text(pack.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 90)
                        .lineLimit(2)
                }
            }

            Divider().opacity(0.45)

            HStack(spacing: 8) {
                Text(L10n.t("device_manager.skin_section.per_device"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 82, alignment: .leading)

                Picker(L10n.t("device_manager.skin_section.broadcast_picker"), selection: $appearanceDeviceId) {
                    Text(L10n.t("device_manager.skin_section.select_broadcast")).tag("")
                    ForEach(state.sortedNearbyDevices, id: \.id) { d in
                        Text(displayName(d)).tag(d.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)

                Picker(
                    L10n.t("device_manager.skin_section.appearance_picker"),
                    selection: Binding<String>(
                        get: { state.heroProfileOverrides[appearanceDeviceId] ?? "" },
                        set: { newId in
                            guard let d = appearanceDevice else { return }
                            state.setHeroProfileOverride(
                                deviceId: d.id,
                                name: displayName(d),
                                profileId: newId.isEmpty ? nil : newId
                            )
                        }
                    )
                ) {
                    if let d = appearanceDevice {
                        let auto = HeadphoneVisualCatalog.resolve(device: d, overrideId: nil)
                        Text(L10n.f("device_manager.skin_section.auto_with_title", auto.title)).tag("")
                        ForEach(HeadphoneVisualCatalog.profiles(for: d.capabilities.formFactor)) { p in
                            Text(p.title).tag(p.id)
                        }
                    } else {
                        Text(L10n.t("device_manager.skin_section.auto")).tag("")
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)
                .disabled(appearanceDevice == nil)
            }

            if !state.heroProfileOverrides.isEmpty {
                let keys = state.heroProfileOverrides.keys.sorted()
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(keys, id: \.self) { devId in
                            let profileId = state.heroProfileOverrides[devId] ?? ""
                            managerListRow(
                                title: state.heroProfileOverrideNames[devId] ?? devId,
                                subtitle: "\(HeadphoneVisualCatalog.profile(id: profileId)?.title ?? profileId) · \(devId)",
                                actionTitle: L10n.t("device_manager.skin_section.restore_auto")
                            ) {
                                state.setHeroProfileOverride(deviceId: devId, name: "", profileId: nil)
                            }
                        }
                    }
                }
                .frame(height: min(96, CGFloat(keys.count) * 42 + 4))
            }
        }
    }

    // MARK: 卡片 2：手动绑定设备

    private var bindingCard: some View {
        managerCard {
            HStack(spacing: 6) {
                Label(L10n.t("device_manager.binding.title"), systemImage: "link")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                if !state.bindings.isEmpty {
                    countBadge(L10n.f("device_manager.binding.bound_count", state.bindings.count), tint: Color.accentColor)
                }
            }

            Text(L10n.t("device_manager.binding.subtitle"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Picker(L10n.t("device_manager.skin_section.broadcast_picker"), selection: $selectedNearbyId) {
                    Text(L10n.t("device_manager.skin_section.select_broadcast")).tag("")
                    ForEach(state.sortedNearbyDevices, id: \.id) { d in
                        Text("\(d.name) (\(d.rssi.map { "\($0)dBm" } ?? "-"))").tag(d.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)

                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.tertiary)

                Picker(L10n.t("device_manager.binding.paired_picker"), selection: $selectedPairedAddr) {
                    Text(L10n.t("device_manager.binding.select_paired")).tag("")
                    ForEach(state.sortedPairedDevices, id: \.address) { p in
                        Text(state.displayPairedName(p)).tag(p.address)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)

                Button(L10n.t("common.bind")) {
                    guard !selectedNearbyId.isEmpty,
                          let paired = state.pairedDevices.first(where: { $0.address == selectedPairedAddr }) else {
                        return
                    }
                    state.bindDevice(deviceId: selectedNearbyId, pairedAddress: paired.address, pairedName: state.displayPairedName(paired))
                }
                .controlSize(.regular)
                .disabled(selectedNearbyId.isEmpty || selectedPairedAddr.isEmpty)
            }

            if !state.bindings.isEmpty {
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(state.bindings, id: \.deviceId) { b in
                            managerListRow(
                                title: b.pairedName,
                                subtitle: "\(b.deviceId) ↔ \(b.pairedAddress)",
                                actionTitle: L10n.t("common.unbind")
                            ) {
                                state.unbindDevice(deviceId: b.deviceId)
                            }
                        }
                    }
                }
                .frame(height: min(100, CGFloat(state.bindings.count) * 42 + 4))
            }
        }
    }

    // MARK: 卡片 3：已忽略设备

    private var ignoredCard: some View {
        managerCard {
            HStack(spacing: 6) {
                Label(L10n.t("device_manager.ignored.title"), systemImage: "eye.slash")
                    .font(.system(size: 12.5, weight: .semibold))
                countBadge("\(state.ignoredDeviceIds.count)")
                Spacer()
            }

            if state.ignoredDeviceIds.isEmpty {
                Text(L10n.t("device_manager.ignored.empty"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                let ids = Array(state.ignoredDeviceIds).sorted()
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(ids, id: \.self) { devId in
                            managerListRow(
                                title: state.ignoredDeviceNames[devId] ?? devId,
                                subtitle: devId,
                                actionTitle: L10n.t("device_manager.ignored.restore_popup")
                            ) {
                                state.unignoreDevice(id: devId)
                            }
                        }
                    }
                }
                .frame(height: min(108, CGFloat(ids.count) * 42 + 4))
            }
        }
    }

    // MARK: 卡片容器与通用行片段

    @ViewBuilder
    private func managerCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            content()
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    private func countBadge(_ text: String, tint: Color? = nil) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(tint ?? .secondary)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 1.5)
            .background((tint ?? Color.primary).opacity(tint == nil ? 0.08 : 0.14), in: Capsule())
    }

    private func managerListRow(
        title: String,
        subtitle: String,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 10).monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button(actionTitle, action: action)
                .controlSize(.mini)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
