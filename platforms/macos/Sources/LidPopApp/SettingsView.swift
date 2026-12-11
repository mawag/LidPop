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
        w.title = "LidPop 设置与校准"
        w.styleMask = [.titled, .closable, .miniaturizable]
        w.center()
        w.isReleasedWhenClosed = false
        self.window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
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
    @State private var saveHint: String = ""

    @State private var screenMode: PopupScreenMode = PopupScreenMode.current
    @State private var isMonitorPaused: Bool = false
    @State private var frozenSnapshot: [FfiHeadphoneState] = []

    @State private var selectedNearbyId: String = ""
    @State private var selectedPairedAddr: String = ""

    private var monitoredDevices: [FfiHeadphoneState] {
        isMonitorPaused ? frozenSnapshot : state.sortedNearbyDevices
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 上半区：实时附近信号监测（分区可视化）
            signalMonitorCard

            // 下半区：双栏卡片化参数布局
            HStack(alignment: .top, spacing: 14) {
                thresholdPolicyCard
                rhythmAndDisplayCard
            }

            // 轻量偏好与管理入口行
            preferencesStrip

            Spacer(minLength: 0)

            // 底部常驻操作栏
            HStack(spacing: 12) {
                launchAtLoginToggle

                Text(saveHint.isEmpty ? "参数保存后即时生效，无需重启 LidPop" : saveHint)
                    .font(.system(size: 11.5))
                    .foregroundStyle(saveHint.contains("失败") ? LidPopPalette.batteryRed : .secondary)

                Spacer()

                Button("恢复默认") {
                    fastRssi = -46
                    normalRssi = -56
                    windowPackets = 3
                    windowMaxMs = 2500
                    dismissSecs = 6
                    cooldownSecs = 25
                    absenceSecs = 7
                    saveHint = "已恢复默认参数（点击「保存」生效）"
                }
                .controlSize(.regular)

                Button("保存") {
                    // 失败时留在窗口里，让底部红字提示能被看到
                    if saveToRuntime() {
                        onClose()
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
            }
            .modifier(FocusRingHiddenModifier())
        }
        .padding(18)
        // 高度交给内容决定，增删一行设置项窗口会跟着变，不会留空白
        .frame(width: 680)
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
            HStack(spacing: 8) {
                Circle()
                    .fill(isMonitorPaused ? LidPopPalette.batteryAmber : LidPopPalette.batteryGreen)
                    .frame(width: 7, height: 7)
                Text("实时附近信号监测")
                    .font(.system(size: 13, weight: .semibold))
                Text("(拖动下方阈值可实时预览分区)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Spacer()

                HStack(spacing: 10) {
                    Label("快弹区 ≥ \(fastRssi)", systemImage: "circle.fill")
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(LidPopPalette.batteryGreen)
                    Label("普通区 ≥ \(normalRssi)", systemImage: "circle.fill")
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                }

                Button(isMonitorPaused ? "继续" : "暂停") {
                    if !isMonitorPaused {
                        frozenSnapshot = state.sortedNearbyDevices
                    }
                    isMonitorPaused.toggle()
                }
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .buttonStyle(.plain)
            }

            if monitoredDevices.isEmpty {
                VStack(spacing: 4) {
                    Text("暂未检测到附近耳机广播")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("打开耳机充电盒靠近 Mac，即可在此处看到实时信号强度与触发分区")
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
                                    .frame(width: 140, alignment: .leading)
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
                                    .frame(width: 40)

                                Text("\(rssi) dBm")
                                    .font(.system(size: 11.5).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 56, alignment: .trailing)
                            }
                        }
                    }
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
            Text("信号阈值与确认策略")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("强信号快弹阈值")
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
                    Text("普通触发阈值")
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
                title: "普通通道包数",
                valueText: "\(windowPackets) 包",
                canDecrement: windowPackets > 1,
                canIncrement: windowPackets < 10,
                onDecrement: { windowPackets = max(1, windowPackets - 1) },
                onIncrement: { windowPackets = min(10, windowPackets + 1) }
            )

            CompactStepperRow(
                title: "确认窗口时长",
                valueText: "\(windowMaxMs) ms",
                canDecrement: windowMaxMs > 500,
                canIncrement: windowMaxMs < 10000,
                onDecrement: { windowMaxMs = max(500, windowMaxMs - 250) },
                onIncrement: { windowMaxMs = min(10000, windowMaxMs + 250) }
            )
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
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
            Text("弹窗节奏与显示偏好")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)

            CompactStepperRow(
                title: "弹窗自动消失",
                valueText: "\(dismissSecs) 秒",
                canDecrement: dismissSecs > 2,
                canIncrement: dismissSecs < 30,
                onDecrement: { dismissSecs = max(2, dismissSecs - 1) },
                onIncrement: { dismissSecs = min(30, dismissSecs + 1) }
            )

            CompactStepperRow(
                title: "弹窗冷却时间",
                valueText: "\(cooldownSecs) 秒",
                canDecrement: cooldownSecs > 5,
                canIncrement: cooldownSecs < 120,
                onDecrement: { cooldownSecs = max(5, cooldownSecs - 1) },
                onIncrement: { cooldownSecs = min(120, cooldownSecs + 1) }
            )

            CompactStepperRow(
                title: "离场解锁时间",
                valueText: "\(absenceSecs) 秒",
                canDecrement: absenceSecs > 3,
                canIncrement: absenceSecs < 30,
                onDecrement: { absenceSecs = max(3, absenceSecs - 1) },
                onIncrement: { absenceSecs = min(30, absenceSecs + 1) }
            )

            Divider().opacity(0.5)

            HStack {
                Text("弹窗显示屏幕")
                    .font(.system(size: 12))
                Spacer()
                Picker("", selection: $screenMode) {
                    ForEach(PopupScreenMode.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .labelsHidden()
                .frame(width: 138)
                .onChange(of: screenMode) { newMode in
                    PopupScreenMode.current = newMode
                }
            }

            HStack {
                Text("本机蓝牙地址")
                    .font(.system(size: 12))
                Spacer()
                TextField("可选（如 aa:bb:cc）", text: $hostMac)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5).monospaced())
                    .frame(width: 138)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .modifier(FocusRingHiddenModifier())
    }

    // MARK: - 轻量偏好与管理入口行

    private var preferencesStrip: some View {
        HStack(spacing: 12) {
            HStack(spacing: 5) {
                Text("菜单栏:")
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
                Text("动效:")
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

            Toggle(
                "投屏防打扰",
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
                    Text(managerCount > 0 ? "设备管理 (\(managerCount))" : "设备管理")
                }
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .modifier(FocusRingHiddenModifier())
    }

    // MARK: - 开机自启

    /// 立即生效，不走「保存」；失败信息复用底部提示（含“失败”会变红）
    private var launchAtLoginToggle: some View {
        HStack(spacing: 4) {
            Toggle(
                "开机自启",
                isOn: Binding(
                    get: { state.launchAtLoginStatus != .disabled },
                    set: { enabled in
                        if let message = state.setLaunchAtLogin(enabled) {
                            saveHint = "开机自启设置失败：\(message)"
                        } else {
                            saveHint = ""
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
                    .help("还需要在「系统设置 → 通用 → 登录项」里允许 LidPop，开机自启才会生效")
            }
        }
    }

    // MARK: - 辅助逻辑

    private func zoneMeta(for rssi: Int) -> (label: String, color: Color) {
        if rssi >= fastRssi {
            return ("快弹", LidPopPalette.batteryGreen)
        } else if rssi >= normalRssi {
            return ("触发", Color.accentColor)
        } else {
            return ("忽略", Color.secondary)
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
            saveHint = "保存失败，请检查 MAC 地址格式"
            return false
        }
        // 成功后窗口会关掉，清空提示，免得下次打开还挂着上一次的状态
        saveHint = ""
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
                    .frame(minWidth: 56, alignment: .center)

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
        VStack(alignment: .leading, spacing: 12) {
            // 顶部标题行
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("设备管理")
                        .font(.system(size: 15, weight: .semibold))
                    Text("管理弹窗皮肤、单设备外观、手动绑定与忽略名单")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("完成") {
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
        .frame(width: 540)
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
                Label("弹窗皮肤与外观", systemImage: "paintbrush.pointed")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Button("打开目录") {
                    state.openSkinsDirectory()
                }
                .controlSize(.small)

                Button {
                    state.reloadSkins()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .controlSize(.small)
                .help("重新扫描本地皮肤目录")
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text("当前皮肤")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 56, alignment: .leading)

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
                        .padding(.leading, 64)
                        .lineLimit(2)
                }
            }

            Divider().opacity(0.45)

            HStack(spacing: 8) {
                Text("单机外观")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 56, alignment: .leading)

                Picker("广播设备", selection: $appearanceDeviceId) {
                    Text("选择广播设备…").tag("")
                    ForEach(state.sortedNearbyDevices, id: \.id) { d in
                        Text(displayName(d)).tag(d.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)

                Picker(
                    "外观",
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
                        Text("自动识别（\(auto.title)）").tag("")
                        ForEach(HeadphoneVisualCatalog.profiles(for: d.capabilities.formFactor)) { p in
                            Text(p.title).tag(p.id)
                        }
                    } else {
                        Text("自动识别").tag("")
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
                                actionTitle: "恢复自动"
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
                Label("手动绑定设备", systemImage: "link")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                if !state.bindings.isEmpty {
                    countBadge("已绑定 \(state.bindings.count)", tint: Color.accentColor)
                }
            }

            Text("解决自定义改名耳机或同款多副无法自动关联的问题")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Picker("广播设备", selection: $selectedNearbyId) {
                    Text("选择广播设备…").tag("")
                    ForEach(state.sortedNearbyDevices, id: \.id) { d in
                        Text("\(d.name) (\(d.rssi.map { "\($0)dBm" } ?? "-"))").tag(d.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)

                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.tertiary)

                Picker("系统已配对", selection: $selectedPairedAddr) {
                    Text("选择已配对…").tag("")
                    ForEach(state.sortedPairedDevices, id: \.address) { p in
                        Text(p.name).tag(p.address)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)

                Button("绑定") {
                    guard !selectedNearbyId.isEmpty,
                          let paired = state.pairedDevices.first(where: { $0.address == selectedPairedAddr }) else {
                        return
                    }
                    state.bindDevice(deviceId: selectedNearbyId, pairedAddress: paired.address, pairedName: paired.name)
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
                                actionTitle: "解绑"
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
                Label("已忽略设备", systemImage: "eye.slash")
                    .font(.system(size: 12.5, weight: .semibold))
                countBadge("\(state.ignoredDeviceIds.count)")
                Spacer()
            }

            if state.ignoredDeviceIds.isEmpty {
                Text("暂无已忽略设备。在弹窗右上角菜单或附近广播中可一键忽略陌生耳机。")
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
                                actionTitle: "恢复弹窗"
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
