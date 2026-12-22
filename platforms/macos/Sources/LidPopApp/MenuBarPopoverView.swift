import AppKit
import HalBridge
import LidPopFFI
import SwiftUI

/// 菜单栏主面板：独立当前音频胶囊 + 我的设备/附近广播定高切换页签 + 单行日志轮播与右侧滑出日志抽屉
struct MenuBarPopoverView: View {
    private enum DeviceListTab: Equatable {
        case paired
        case nearby
    }

    @ObservedObject var state: AppState

    @State private var expandedAddress: String?
    @State private var activeTab: DeviceListTab = .paired
    @State private var showLogDrawer: Bool = false
    @State private var logLevel: LidPopLogLevel = LidPopLogger.level
    @State private var copiedLogs: Bool = false
    @Namespace private var tabNS
    @Namespace private var logLevelNS

    /// 中央列表区固定高度：无论切换页签或展开设备卡片，窗口总高始终恒定，避免 MenuBarExtra 裁切顶底栏
    private let listAreaHeight: CGFloat = 286

    var body: some View {
        let _ = state.appLanguage
        ZStack {
            mainContent
                .opacity(showLogDrawer ? 0.15 : 1.0)
                .allowsHitTesting(!showLogDrawer)

            if showLogDrawer {
                logDrawerOverlay
                    .transition(.move(edge: .trailing))
            }
        }
        .frame(width: 368)
        .modifier(FocusRingHiddenModifier())
        .background(
            MenuBarWindowActivationObserver(
                onActivate: {
                    refreshOnPanelOpen()
                },
                onDeactivate: {
                    // 失焦收起后立即退回主页面，下次打开面板直接呈现主页
                    showLogDrawer = false
                }
            )
        )
        .onAppear {
            refreshOnPanelOpen()
        }
        .onChange(of: preferredActiveAddress) { newAddr in
            guard let newAddr else { return }
            if expandedAddress != newAddr {
                withAnimation(LidPopMotion.springSnappy) {
                    expandedAddress = newAddr
                }
            }
        }
    }

    // MARK: - 主视图

    private var mainContent: some View {
        VStack(alignment: .leading, spacing: 11) {
            // 顶部标题与扫描状态
            HStack(spacing: 6) {
                Text("LidPop")
                    .font(.system(size: 15, weight: .bold))
                Circle()
                    .fill(state.isScanningHealthy ? LidPopPalette.batteryGreen : (state.bluetoothAvailability.needsAttention ? LidPopPalette.batteryAmber : Color.secondary))
                    .frame(width: 6, height: 6)
                Spacer()
                Text(state.statusMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(state.statusMessage)
            }

            // 独立「当前音频」胶囊卡片（高清音质锁定显性化）
            HStack(spacing: 10) {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 26, height: 26)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.f("menubar.default_output_format", state.defaultOutput))
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    Text(L10n.f("menubar.input_locked_format", state.defaultInput))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button(L10n.t("menubar.switch_to_speakers")) {
                    state.switchToBuiltInSpeaker()
                }
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .buttonStyle(.plain)
                .help(L10n.t("menubar.switch_to_speakers.help"))
            }
            .padding(10)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
            )

            // 顶部切换条（我的设备 | 附近广播）+ 刷新按钮
            deviceTabHeader

            // 定高内容区：避免切换页签时动态改变高度导致 MenuBarExtra 裁切窗口；
            // 蓝牙引导卡也放在这块高度里，出现或消失时面板总高不变
            VStack(spacing: 7) {
                if state.bluetoothAvailability.needsAttention {
                    bluetoothGuideCard
                }
                deviceTabContent
                    .frame(maxHeight: .infinity)
            }
            .frame(height: listAreaHeight)

            // 底部单行最新日志轮播条 + 滑出抽屉入口
            HStack(spacing: 8) {
                Text(state.logs.first?.formattedLine ?? L10n.t("menubar.logs.waiting"))
                    .font(.system(size: 10.5).monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Button(L10n.t("menubar.logs.view")) {
                    withAnimation(LidPopMotion.springSnappy) {
                        showLogDrawer = true
                    }
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            Divider()

            // 底部工具栏
            HStack(spacing: 10) {
                Button {
                    state.previewPopup()
                } label: {
                    Label(L10n.t("menubar.footer.open_popup"), systemImage: "sparkles")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.plain)
                .disabled(!state.canPreviewPopup)
                .opacity(state.canPreviewPopup ? 1.0 : 0.45)
                .help(state.canPreviewPopup ? L10n.t("menubar.footer.open_popup.help") : L10n.t("menubar.footer.open_popup.disabled_help"))

                Button {
                    state.openBatteryAnalytics()
                } label: {
                    Label(L10n.t("menubar.footer.battery"), systemImage: "chart.xyaxis.line")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.plain)

                Button {
                    state.openSettings()
                } label: {
                    Label(L10n.t("menubar.footer.settings"), systemImage: "slider.horizontal.3")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.plain)

                Spacer()

                Button(L10n.t("menubar.footer.quit")) {
                    state.stopAndQuit()
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(LidPopPalette.batteryRed)
                .buttonStyle(.plain)
            }
        }
        .padding(14)
    }

    // MARK: - 蓝牙关闭 / 未授权引导

    private var bluetoothGuideCard: some View {
        let availability = state.bluetoothAvailability
        let isRelaunchAction = availability == .relaunchRequired || availability == .classicSessionResetRequired
        let showActionButton = availability == .relaunchRequired
            || (availability == .classicSessionResetRequired && state.canAutoRelaunchApp)
            || !availability.settingsURLs.isEmpty
        let symbol: String = {
            switch availability {
            case .unauthorized: return "hand.raised.fill"
            case .relaunchRequired, .classicSessionResetRequired: return "arrow.clockwise.circle.fill"
            case .unsupported: return "exclamationmark.triangle.fill"
            default: return "antenna.radiowaves.left.and.right.slash"
            }
        }()
        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(LidPopPalette.batteryAmber)
                .frame(width: 26, height: 26)
                .background(LidPopPalette.batteryAmber.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(availability.title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Text(availability.subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)

            if showActionButton {
                Button(
                    isRelaunchAction
                        ? L10n.t("bluetooth.action.relaunch")
                        : L10n.t("bluetooth.action.open_settings")
                ) {
                    if isRelaunchAction {
                        state.relaunchApp()
                    } else {
                        state.openBluetoothSettings()
                    }
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .buttonStyle(.plain)
                .fixedSize()
            }
        }
        .padding(10)
        .background(LidPopPalette.batteryAmber.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(LidPopPalette.batteryAmber.opacity(0.28), lineWidth: 0.5)
        )
    }

    // MARK: - 设备手风琴卡片

    @ViewBuilder
    private func deviceCard(for paired: FfiPairedDevice) -> some View {
        let pairedName = state.displayPairedName(paired)
        let adv = state.matchedNearby(for: paired)
        let native = state.nativeStates[AppState.normMac(paired.address)]
        let displayBattery = state.displayBattery(for: paired, adv: adv)
        let displayWear = state.displayWear(for: paired, adv: adv)
        let activeMode = state.effectiveNoiseMode(
            deviceId: adv?.id,
            mac: paired.address,
            adv: adv,
            native: native
        )
        let modes = state.ancModes(for: paired, adv: adv, native: native)
        let isExpanded = expandedAddress == paired.address
        let isOut = state.isDefaultOutput(mac: paired.address)
        let isOverEar = state.isOverEar(for: paired, adv: adv, battery: displayBattery)
        let isConnecting = state.pendingConnectDevice == paired.address || (adv != nil && state.pendingConnectDevice == adv?.id)
        let isSwitchingNoise = state.pendingNoiseDevice == paired.address || (adv != nil && state.pendingNoiseDevice == adv?.id)

        VStack(alignment: .leading, spacing: 9) {
            // 卡片头部（点击整行展开/折叠）
            Button {
                withAnimation(LidPopMotion.springSnappy) {
                    expandedAddress = isExpanded ? nil : paired.address
                }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: isOverEar ? "headphones" : "airpodspro")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(paired.connected ? Color.accentColor : Color.secondary)
                        .frame(width: 28, height: 28)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(paired.connected ? LidPopPalette.batteryGreen : Color.secondary.opacity(0.45))
                                .frame(width: 6, height: 6)
                            Text(pairedName)
                                .font(.system(size: 12.5, weight: .semibold))
                                .lineLimit(1)
                            if let wear = formatWear(displayWear) {
                                Text(wear)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                            }
                        }

                        if let bat = displayBattery {
                            Text(formatBattery(bat))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        } else {
                            Text(paired.connected ? L10n.t("menubar.status.connected") : paired.address)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 4)

                    if let rssi = adv?.rssi {
                        Text("\(rssi) dBm")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // 展开内容区：降噪分段滑动条 + 降噪档位子选项 + 状态化主按钮 + 弹窗预览入口
            if isExpanded {
                if !modes.isEmpty {
                    let activeNoiseState = state.effectiveNoiseControlState(
                        deviceId: adv?.id,
                        mac: paired.address,
                        adv: adv,
                        native: native
                    )
                    let ncCap = state.ancModeCapability(for: paired, adv: adv, mode: .noiseCancellation)
                    let showNcLevels = activeMode == .noiseCancellation
                        && (ncCap.level != nil || ncCap.subToggles.contains("auto_noise"))
                    VStack(spacing: 6) {
                        AncSegmentedControl(
                            modes: modes,
                            activeMode: activeMode,
                            isSwitching: isSwitchingNoise,
                            compact: true
                        ) { selected in
                            state.setNoiseMode(
                                target: paired.address,
                                label: pairedName,
                                mode: selected,
                                deviceId: adv?.id
                            )
                        }

                        if showNcLevels {
                            AncLevelControl(
                                capability: ncCap,
                                activeLevel: activeNoiseState?.level,
                                activeToggles: activeNoiseState?.activeToggles ?? [],
                                isSwitching: isSwitchingNoise,
                                compact: true
                            ) { level, levelTitle in
                                state.setNoiseLevel(
                                    target: paired.address,
                                    label: pairedName,
                                    mode: .noiseCancellation,
                                    level: level,
                                    levelTitle: levelTitle,
                                    deviceId: adv?.id
                                )
                            } onSelectAutoNoise: {
                                state.setAutoNoise(
                                    target: paired.address,
                                    label: pairedName,
                                    enabled: true,
                                    deviceId: adv?.id
                                )
                            }
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                }

                if let summary = state.batterySummaries[AppState.normMac(paired.address)],
                   let estHours = summary.primaryEstimatedHours {
                    Button {
                        state.openBatteryAnalytics(mac: paired.address)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "battery.100")
                                .font(.system(size: 10.5))
                                .foregroundStyle(LidPopPalette.batteryGreen)
                            if let sev = summary.balanceSeverity {
                                Text(L10n.f("menubar.card.battery_summary_tws", estHours, BatteryTextHelper.balanceTitle(sev)))
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            } else {
                                Text(L10n.f("menubar.card.battery_summary_single", estHours))
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 7) {
                    Button {
                        if isOut {
                            state.switchToBuiltInSpeaker()
                        } else if paired.connected {
                            state.switchAudioOutput(hint: paired.address)
                        } else {
                            state.connectAndSwitchOutput(target: paired.address, label: pairedName)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if isConnecting {
                                ProgressView().controlSize(.mini)
                                Text(L10n.t("menubar.card.connecting"))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            } else if isOut {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                                Text(L10n.t("menubar.card.current_default_output"))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            } else {
                                Text(paired.connected ? L10n.t("menubar.card.set_default_output") : L10n.t("menubar.card.connect_and_switch"))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6.5)
                        .foregroundStyle(isOut && !isConnecting ? LidPopPalette.batteryGreen : Color.white)
                        .background(
                            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                                .fill(isOut && !isConnecting ? LidPopPalette.batteryGreen.opacity(0.16) : Color.accentColor)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(isConnecting)

                    Button(L10n.t("menubar.card.switch_output_only")) {
                        state.switchAudioOutput(hint: paired.address)
                    }
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6.5)
                    .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                    .buttonStyle(.plain)

                    Button {
                        state.previewPopup(for: state.previewState(for: paired))
                    } label: {
                        Image(systemName: "rectangle.portrait.and.arrow.right")
                            .font(.system(size: 11))
                            .padding(6.5)
                            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("menubar.card.preview_popup.help"))

                    Button {
                        state.openBatteryAnalytics(mac: paired.address)
                    } label: {
                        Image(systemName: "chart.xyaxis.line")
                            .font(.system(size: 11))
                            .padding(6.5)
                            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("menubar.card.battery_analytics.help"))
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isExpanded ? Color.primary.opacity(0.055) : Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isExpanded ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.06),
                    lineWidth: isExpanded ? 1.0 : 0.5
                )
        )
    }

    // MARK: - 设备 / 附近广播切换页签

    private var deviceTabHeader: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                deviceTabButton(
                    tab: .paired,
                    title: L10n.t("menubar.tab.my_devices"),
                    count: state.pairedDevices.count
                )
                deviceTabButton(
                    tab: .nearby,
                    title: L10n.t("menubar.tab.nearby"),
                    count: state.nearbyDevices.count
                )
            }
            .padding(2.5)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            Spacer()

            Button {
                state.refreshPaired()
            } label: {
                Label(L10n.t("common.refresh"), systemImage: "arrow.clockwise")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
    }

    private func deviceTabButton(tab: DeviceListTab, title: String, count: Int) -> some View {
        let selected = activeTab == tab
        return Button {
            withAnimation(LidPopMotion.springSnappy) {
                activeTab = tab
            }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        (selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.08)),
                        in: Capsule()
                    )
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor).opacity(0.95))
                        .shadow(color: .black.opacity(0.07), radius: 2, y: 1)
                        .matchedGeometryEffect(id: "deviceTabThumb", in: tabNS)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var deviceTabContent: some View {
        if activeTab == .paired {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 7) {
                    if state.sortedPairedDevices.isEmpty {
                        Text(L10n.t("menubar.empty.paired"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                    } else {
                        ForEach(state.sortedPairedDevices, id: \.address) { paired in
                            deviceCard(for: paired)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 6) {
                    if state.sortedNearbyDevices.isEmpty {
                        VStack(spacing: 5) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .font(.system(size: 20))
                                .foregroundStyle(.tertiary)
                            Text(L10n.t("menubar.empty.nearby.title"))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text(L10n.t("menubar.empty.nearby.subtitle"))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 16)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 64)
                    } else {
                        ForEach(state.sortedNearbyDevices, id: \.id) { dev in
                            nearbyDeviceRow(dev)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func nearbyDeviceRow(_ dev: FfiHeadphoneState) -> some View {
        let isIgnored = state.ignoredDeviceIds.contains(dev.id)
        let isUnbound = state.matchedPaired(for: dev) == nil
        let title = state.displayName(for: dev)

        return HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 2.5) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Text(formatBattery(dev.battery))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if let rssi = dev.rssi {
                Text("\(rssi) dBm")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 4) {
                if isUnbound {
                    compactActionPill(L10n.t("common.bind")) {
                        state.openSettingsForBinding(nearbyDeviceId: dev.id)
                    }
                }
                compactActionPill(
                    isIgnored ? L10n.t("common.ignored") : L10n.t("common.ignore"),
                    tint: isIgnored ? LidPopPalette.batteryAmber : nil
                ) {
                    if isIgnored {
                        state.unignoreDevice(id: dev.id)
                    } else {
                        state.ignoreDevice(id: dev.id, name: title)
                    }
                }
                compactActionPill(L10n.t("common.connect"), tint: Color.accentColor) {
                    state.connectAndSwitchOutput(target: dev.id, label: title)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private func compactActionPill(_ title: String, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(tint ?? Color.primary.opacity(0.85))
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                (tint ?? Color.primary).opacity(tint == nil ? 0.075 : 0.14),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .buttonStyle(.plain)
    }

    // MARK: - 右侧滑出式运行日志抽屉（临时页，失焦后自动复位回主页面）

    private var logDrawerOverlay: some View {
        VStack(alignment: .leading, spacing: 11) {
            // 顶部导航栏
            HStack(spacing: 8) {
                Button {
                    withAnimation(LidPopMotion.springSnappy) {
                        showLogDrawer = false
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(L10n.t("common.back"))
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.075), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Text(L10n.t("menubar.logs_drawer.title"))
                    .font(.system(size: 13.5, weight: .semibold))

                Spacer()

                if !state.logs.isEmpty {
                    Button {
                        copyLogsToPasteboard()
                    } label: {
                        Image(systemName: copiedLogs ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(copiedLogs ? LidPopPalette.batteryGreen : Color.secondary)
                            .frame(width: 26, height: 26)
                            .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(copiedLogs ? L10n.t("menubar.logs_drawer.copied.help") : L10n.t("menubar.logs_drawer.copy.help"))
                }

                Button {
                    NSWorkspace.shared.open(LidPopLogger.logURL)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.forward.square")
                            .font(.system(size: 11))
                        Text(L10n.t("menubar.logs_drawer.log_file"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(L10n.t("menubar.logs_drawer.log_file.help"))
            }

            // 日志级别切换卡片：语义色点 + 弹性滑块
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Text(L10n.t("menubar.logs_drawer.level_label"))
                        .font(.system(size: 11.5, weight: .semibold))
                    Spacer()
                    Text(logLevel.name.uppercased())
                        .font(.system(size: 9.5, weight: .bold).monospaced())
                        .foregroundStyle(logLevelColor(logLevel))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(logLevelColor(logLevel).opacity(0.14), in: Capsule())
                }

                HStack(spacing: 3) {
                    ForEach(LidPopLogLevel.allCases.reversed()) { level in
                        let isSelected = logLevel == level
                        let tint = logLevelColor(level)
                        Button {
                            setLogLevel(level)
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(tint)
                                    .frame(width: 5.5, height: 5.5)
                                    .opacity(isSelected ? 1.0 : 0.55)
                                Text(level.localizedTitle)
                                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5.5)
                            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                            .background {
                                if isSelected {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color(nsColor: .controlBackgroundColor).opacity(0.95))
                                        .shadow(color: .black.opacity(0.07), radius: 2.5, y: 1)
                                        .matchedGeometryEffect(id: "logLevelThumb", in: logLevelNS)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10.5, style: .continuous))

                Text(logLevel.localizedHint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            .padding(10)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
            )

            // 日志内容容器
            Group {
                if state.logs.isEmpty {
                    VStack(spacing: 7) {
                        Spacer()
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 20))
                            .foregroundStyle(.tertiary)
                        Text(logLevel == .error ? L10n.t("menubar.logs_drawer.empty.error_title") : L10n.t("menubar.logs_drawer.empty.default_title"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(
                            logLevel == .error
                                ? L10n.t("menubar.logs_drawer.empty.error_hint")
                                : L10n.f("menubar.logs_drawer.empty.default_hint", logLevel.localizedTitle)
                        )
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)

                        if logLevel == .error {
                            Button(L10n.t("menubar.logs_drawer.switch_to_info")) {
                                setLogLevel(.info)
                            }
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .buttonStyle(.plain)
                            .padding(.top, 2)
                        }
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(state.logs.enumerated()), id: \.element.id) { idx, entry in
                                Text(entry.formattedLine)
                                    .font(.system(size: 10.5).monospaced())
                                    .foregroundStyle(logLineColor(entry))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                                if idx < state.logs.count - 1 {
                                    Divider().opacity(0.35)
                                }
                            }
                        }
                        .padding(10)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial)
    }

    private func setLogLevel(_ level: LidPopLogLevel) {
        withAnimation(LidPopMotion.springSnappy) {
            logLevel = level
        }
        LidPopLogger.level = level
    }

    private func copyLogsToPasteboard() {
        let text = state.logs.map(\.formattedLine).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedLogs = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            copiedLogs = false
        }
    }

    private func logLevelColor(_ level: LidPopLogLevel) -> Color {
        switch level {
        case .error: return LidPopPalette.batteryRed
        case .info: return Color.accentColor
        case .debug: return LidPopPalette.batteryAmber
        }
    }

    private func logLineColor(_ entry: AppLogEntry) -> Color {
        if entry.level == .error || entry.kind == .error {
            return LidPopPalette.batteryRed
        }
        if entry.kind == .popupTriggered {
            return Color.accentColor
        }
        return Color.primary.opacity(0.78)
    }

    // MARK: - 辅助逻辑

    /// 当前最活跃的设备地址：已连接且默认输出 -> 其他已连接 -> 排序首位
    private var preferredActiveAddress: String? {
        let devices = state.sortedPairedDevices
        if let activeOut = devices.first(where: { p in
            guard p.connected else { return false }
            return state.isDefaultOutput(mac: p.address)
        }) {
            return activeOut.address
        }
        if let firstConnected = devices.first(where: \.connected) {
            return firstConnected.address
        }
        return devices.first?.address
    }

    private func formatWear(_ w: FfiWearState?) -> String? {
        guard let w else { return nil }
        switch (w.leftInEar, w.rightInEar) {
        case (true?, true?): return L10n.t("wear.wearing")
        case (true?, false?): return L10n.t("wear.left_in_ear")
        case (false?, true?): return L10n.t("wear.right_in_ear")
        case (true?, nil), (nil, true?): return L10n.t("wear.in_ear")
        case (false?, false?): return L10n.t("wear.not_worn")
        default: return nil
        }
    }

    private func formatBattery(_ b: FfiBatteryInfo) -> String {
        if let s = b.single {
            return L10n.f("menubar.battery.single_format", Int(s), b.chargingSingle ? " ⚡" : "")
        }
        let fmt: (UInt8?, Bool) -> String = { v, c in
            guard let v else { return "-" }
            return "\(v)%\(c ? "⚡" : "")"
        }
        return L10n.f(
            "menubar.battery.tws_format",
            fmt(b.left, b.chargingLeft),
            fmt(b.right, b.chargingRight),
            fmt(b.caseBox, b.chargingCase)
        )
    }

    private func refreshOnPanelOpen() {
        // 每次点开菜单栏窗口立即复位临时日志页、同步日志级别并刷新设备与音频路由
        showLogDrawer = false
        logLevel = LidPopLogger.level
        state.refreshAudioNames()
        state.refreshPaired()
        state.recheckBluetoothAuthorization()
        expandedAddress = preferredActiveAddress
    }
}

/// 监听 MenuBarExtra(.window) 宿主窗口激活与失焦事件。
/// macOS 收起菜单栏窗口时仅隐藏 NSWindow 而不销毁视图树，因此需要在激活与失焦时手动刷新及复位临时状态。
private struct MenuBarWindowActivationObserver: NSViewRepresentable {
    var onActivate: () -> Void
    var onDeactivate: () -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onActivate = onActivate
        view.onDeactivate = onDeactivate
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.onActivate = onActivate
        nsView.onDeactivate = onDeactivate
    }

    final class ObserverView: NSView {
        var onActivate: (() -> Void)?
        var onDeactivate: (() -> Void)?
        private var keyObserver: NSObjectProtocol?
        private var resignObserver: NSObjectProtocol?
        private weak var observedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attach(to: window)
        }

        private func attach(to newWindow: NSWindow?) {
            if observedWindow === newWindow { return }
            clearObservers()
            observedWindow = newWindow
            guard let win = newWindow else { return }

            keyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                DispatchQueue.main.async {
                    self?.onActivate?()
                }
            }

            resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                DispatchQueue.main.async {
                    self?.onDeactivate?()
                }
            }
        }

        private func clearObservers() {
            if let keyObserver {
                NotificationCenter.default.removeObserver(keyObserver)
                self.keyObserver = nil
            }
            if let resignObserver {
                NotificationCenter.default.removeObserver(resignObserver)
                self.resignObserver = nil
            }
        }

        deinit {
            clearObservers()
        }
    }
}
