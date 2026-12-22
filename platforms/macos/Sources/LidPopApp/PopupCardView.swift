import LidPopFFI
import SwiftUI

/// 能力驱动弹窗卡片：只读取 `device.capabilities` 与状态字段渲染，不允许按品牌写分支
struct PopupCardView: View {
    @ObservedObject var model: ActivePopupModel
    @ObservedObject var state: AppState

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    /// 点击右上角「重播」时递增，让主视觉从头播一遍开盖序列
    @State private var replayToken: Int = 0

    private var reduceMotion: Bool {
        state.motionPreference.shouldReduceMotion(systemReduceMotion: systemReduceMotion)
    }

    private var device: FfiHeadphoneState {
        model.device
    }

    private var pairedMatch: FfiPairedDevice? {
        state.matchedPaired(for: device)
    }

    private var isPreviewFromPaired: Bool {
        device.id.hasPrefix("paired:")
    }

    private var effectiveConnected: Bool {
        pairedMatch?.connected ?? (device.connection == .connected)
    }

    private var effectiveBattery: FfiBatteryInfo {
        if let pairedMatch,
           let bat = state.displayBattery(for: pairedMatch, adv: isPreviewFromPaired ? nil : device) {
            return bat
        }
        return device.battery
    }

    private var effectiveWear: FfiWearState? {
        if let pairedMatch {
            return state.displayWear(for: pairedMatch, adv: isPreviewFromPaired ? nil : device)
        }
        return device.wear
    }

    private var displayTitle: String {
        if let pairedMatch {
            return state.displayPairedName(pairedMatch)
        }
        return device.name
    }

    private var isConnecting: Bool {
        state.pendingConnectDevice == device.id || state.pendingConnectDevice == pairedMatch?.address
    }

    private var isSwitchingNoise: Bool {
        let target = device.classicMac ?? pairedMatch?.address ?? device.id
        return state.pendingNoiseDevice == target || state.pendingNoiseDevice == device.id
    }

    private var isAnyCharging: Bool {
        let b = effectiveBattery
        return b.chargingLeft || b.chargingRight || b.chargingCase || b.chargingSingle
    }

    private var effectiveNoiseState: FfiNoiseControlState? {
        let targetMac = pairedMatch?.address ?? device.classicMac
        let native = targetMac.flatMap { state.nativeStates[AppState.normMac($0)] }
        return state.effectiveNoiseControlState(
            deviceId: device.id,
            mac: targetMac,
            adv: device,
            native: native
        )
    }

    private var effectiveNoiseMode: FfiAncMode? {
        effectiveNoiseState?.mode
    }

    private var isCurrentDefaultOutput: Bool {
        state.isDefaultOutput(mac: pairedMatch?.address ?? device.classicMac)
    }

    var body: some View {
        // 订阅语言切换状态，确保弹窗展开期间切语言也能即时刷新全部文案
        let _ = state.appLanguage
        ZStack(alignment: .top) {
            VStack(spacing: 12) {
                // 顶部：设备名 + 状态胶囊 + 3D视角切换/更多/关闭
                headerSection

                // 中部主视觉（四段式开盖 / 皮肤贴图 + 声场共振）
                HeadphoneStageView(
                    scene: state.heroScene(for: device),
                    noiseMode: effectiveNoiseMode,
                    isCharging: isAnyCharging,
                    isOpen: device.lidOpen ?? true,
                    isActive: model.isPresented,
                    appearanceToken: model.appearanceToken,
                    replayToken: replayToken,
                    reduceMotion: reduceMotion
                )

                // 电量微仪表区（TWS 三枚环形 vs 头戴式宽体卡）
                batterySection

                // 降噪分段控制区（能力驱动，无降噪能力自动隐藏）
                noiseControlSection

                // 内联错误提示条（例如双连手机占用 RFCOMM 通道时直接提示原因）
                if let err = state.activePopupError {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(LidPopPalette.batteryAmber)
                        Text(err)
                            .font(.caption2)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(LidPopPalette.batteryAmber.opacity(0.16), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                // 底部状态化主操作按钮
                primaryActionButton

                // 底部倒计时进度提示文案（隔离在独立子视图内，避免 50ms 重建主卡片）
                PopupCountdownFooter(countdown: model.countdown, language: state.appLanguage)
            }
            .padding(.horizontal, 18)
            .padding(.top, 18)
            .padding(.bottom, 14)
        }
        .frame(width: 344)
        .modifier(FocusRingHiddenModifier())
        .clipShape(RoundedRectangle(cornerRadius: LidPopPopup.cornerRadius, style: .circular))
        .overlay(
            RoundedRectangle(cornerRadius: LidPopPopup.cornerRadius, style: .circular)
                .strokeBorder(
                    Color.white.opacity(colorScheme == .dark ? 0.16 : 0.34),
                    lineWidth: 0.5
                )
        )
    }

    // MARK: - 顶部信息区

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                Text(displayTitle)
                    .font(.system(size: 16.5, weight: .semibold))
                    .lineLimit(1)

                HStack(spacing: 6) {
                    // 连接状态胶囊
                    HStack(spacing: 4) {
                        Circle()
                            .fill(effectiveConnected ? LidPopPalette.batteryGreen : Color.secondary.opacity(0.6))
                            .frame(width: 5.5, height: 5.5)
                        Text(effectiveConnected ? L10n.t("popup.status.connected") : L10n.t("popup.status.nearby"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(effectiveConnected ? LidPopPalette.batteryGreen : Color.secondary)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(
                        (effectiveConnected ? LidPopPalette.batteryGreen : Color.secondary)
                            .opacity(0.14),
                        in: Capsule()
                    )

                    if let rssi = device.rssi {
                        HStack(spacing: 4) {
                            SignalStrengthBars(rssi: rssi)
                            Text("\(rssi) dBm")
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let wearText = wearLabel(effectiveWear) {
                        Text("· \(wearText)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer(minLength: 4)

            HStack(spacing: 5) {
                if pairedMatch == nil {
                    Button {
                        state.openSettingsForBinding(nearbyDeviceId: device.id)
                    } label: {
                        Image(systemName: "link")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .background(Color.accentColor.opacity(0.14), in: Circle())
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("popup.action.bind.help"))
                }

                // 重播开盖动画
                Button {
                    replayToken &+= 1
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.07), in: Circle())
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(L10n.t("popup.action.replay.help"))

                if !device.id.hasPrefix("paired:") {
                    Menu {
                        Button(L10n.t("popup.action.ignore_device"), role: .destructive) {
                            state.ignoreDevice(id: device.id, name: displayTitle)
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .background(Color.primary.opacity(0.07), in: Circle())
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: 24, height: 24)
                    .help(L10n.t("popup.action.more.help"))
                }

                Button {
                    state.dismissActivePopup(deviceId: device.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.07), in: Circle())
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(L10n.t("popup.action.close.help"))
            }
        }
    }

    // MARK: - 电量微仪表区

    @ViewBuilder
    private var batterySection: some View {
        let bat = effectiveBattery
        if device.capabilities.formFactor == .overEarSingle {
            OverEarBatteryWideCard(
                percent: bat.single,
                charging: bat.chargingSingle,
                isPresented: model.isPresented,
                reduceMotion: reduceMotion,
                language: state.appLanguage
            )
        } else {
            let wear = effectiveWear
            let leftDimmed = (wear?.leftInEar == false && wear?.rightInEar == true)
            let rightDimmed = (wear?.rightInEar == false && wear?.leftInEar == true)

            HStack(spacing: 10) {
                BatteryRingTile(
                    label: L10n.t("popup.battery.left"),
                    percent: bat.left,
                    charging: bat.chargingLeft,
                    dimmed: leftDimmed,
                    isPresented: model.isPresented,
                    reduceMotion: reduceMotion
                )
                BatteryRingTile(
                    label: L10n.t("popup.battery.right"),
                    percent: bat.right,
                    charging: bat.chargingRight,
                    dimmed: rightDimmed,
                    isPresented: model.isPresented,
                    reduceMotion: reduceMotion
                )
                BatteryRingTile(
                    label: L10n.t("popup.battery.case"),
                    percent: bat.caseBox,
                    charging: bat.chargingCase,
                    dimmed: false,
                    isPresented: model.isPresented,
                    reduceMotion: reduceMotion
                )
            }
        }
    }

    // MARK: - 降噪控制区

    @ViewBuilder
    private var noiseControlSection: some View {
        if let nc = device.capabilities.noiseControl, !nc.modes.isEmpty {
            switch device.capabilities.controlTransport {
            case .none:
                EmptyView()
            case .l2cap, .rfcomm, .bleGatt:
                let modes = nc.modes.map(\.mode)
                let ncCap = nc.modes.first { $0.mode == .noiseCancellation }
                let showNcLevels = effectiveNoiseMode == .noiseCancellation
                    && ncCap.map { $0.level != nil || $0.subToggles.contains("auto_noise") } == true
                let target = pairedMatch?.address ?? device.classicMac ?? device.id
                VStack(spacing: 6) {
                    AncSegmentedControl(
                        modes: modes,
                        activeMode: effectiveNoiseMode,
                        isSwitching: isSwitchingNoise,
                        compact: false
                    ) { selected in
                        state.setNoiseMode(
                            target: target,
                            label: displayTitle,
                            mode: selected,
                            deviceId: device.id
                        )
                    }

                    if showNcLevels, let ncCap {
                        AncLevelControl(
                            capability: ncCap,
                            activeLevel: effectiveNoiseState?.level,
                            activeToggles: effectiveNoiseState?.activeToggles ?? [],
                            isSwitching: isSwitchingNoise,
                            compact: false
                        ) { level, levelTitle in
                            state.setNoiseLevel(
                                target: target,
                                label: displayTitle,
                                mode: .noiseCancellation,
                                level: level,
                                levelTitle: levelTitle,
                                deviceId: device.id
                            )
                        } onSelectAutoNoise: {
                            state.setAutoNoise(
                                target: target,
                                label: displayTitle,
                                enabled: true,
                                deviceId: device.id
                            )
                        }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }

                    if let noiseState = effectiveNoiseState {
                        Text(noiseSubtitle(for: noiseState, capability: ncCap))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .transition(.opacity)
                            .animation(.easeInOut(duration: 0.2), value: noiseState)
                    }
                }
            }
        }
    }

    private func noiseSubtitle(for noiseState: FfiNoiseControlState, capability: FfiModeCapability?) -> String {
        if noiseState.mode == .noiseCancellation {
            if noiseState.activeToggles.contains("auto_noise") {
                return L10n.t("anc.nc.adaptive_subtitle")
            }
            if let levelTitle = AncLevelHelper.titleForLevel(noiseState.level, in: capability) {
                return L10n.f("anc.nc.level_subtitle", levelTitle)
            }
        }
        return noiseState.mode.subtitle
    }

    // MARK: - 状态化主操作按钮

    private var primaryActionButton: some View {
        Button {
            if isCurrentDefaultOutput {
                state.switchToBuiltInSpeaker()
            } else if effectiveConnected {
                if let mac = pairedMatch?.address ?? device.classicMac {
                    state.switchAudioOutput(hint: mac)
                } else {
                    state.connectAndSwitchOutput(target: device.id, label: displayTitle)
                }
            } else {
                let target = pairedMatch?.address ?? device.id
                state.connectAndSwitchOutput(target: target, label: displayTitle)
            }
        } label: {
            HStack(spacing: 6) {
                if isConnecting {
                    ProgressView()
                        .controlSize(.small)
                    Text(L10n.t("popup.button.connecting"))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                } else if isCurrentDefaultOutput {
                    Image(systemName: "checkmark.circle.fill")
                        .modifier(SymbolReplaceModifier())
                    Text(L10n.t("popup.button.already_default"))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                } else if effectiveConnected {
                    Image(systemName: "speaker.wave.2.fill")
                        .modifier(SymbolReplaceModifier())
                    Text(L10n.t("popup.button.switch_default"))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                } else {
                    Image(systemName: "headphones")
                        .modifier(SymbolReplaceModifier())
                    Text(L10n.t("popup.button.connect_and_switch"))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .font(.system(size: 13, weight: .semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .foregroundStyle(isCurrentDefaultOutput && !isConnecting ? LidPopPalette.batteryGreen : Color.white)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(
                        isCurrentDefaultOutput && !isConnecting
                            ? LidPopPalette.batteryGreen.opacity(0.16)
                            : Color.accentColor
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        isCurrentDefaultOutput && !isConnecting
                            ? LidPopPalette.batteryGreen.opacity(0.32)
                            : Color.clear,
                        lineWidth: 0.75
                    )
            )
            .animation(LidPopMotion.springSnappy, value: isCurrentDefaultOutput)
        }
        .buttonStyle(.plain)
        .disabled(isConnecting)
    }

    private func wearLabel(_ w: FfiWearState?) -> String? {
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
}

// MARK: - 独立倒计时子视图（隔离 50ms 刷新，避免影响 3D 主舞台）

private struct PopupCountdownFooter: View {
    @ObservedObject var countdown: PopupCountdownModel
    let language: AppLanguage

    var body: some View {
        let _ = language
        Text(
            countdown.isHovered
                ? L10n.t("popup.countdown.paused")
                : L10n.f("popup.countdown.closing_in", countdown.remainingSeconds)
        )
            .font(.system(size: 10.5))
            .foregroundStyle(countdown.isHovered ? LidPopPalette.batteryAmber : .secondary)
            .animation(.easeInOut(duration: 0.2), value: countdown.isHovered)
    }
}

// MARK: - TWS 环形电量微仪表

private struct BatteryRingTile: View {
    let label: String
    let percent: UInt8?
    let charging: Bool
    let dimmed: Bool
    let isPresented: Bool
    let reduceMotion: Bool

    private var targetProgress: CGFloat {
        guard let p = percent else { return 0 }
        return CGFloat(min(100, Int(p))) / 100.0
    }

    /// 圆环进度直接由当前电量与呈现状态派生，避免与文本状态脱节
    private var displayedProgress: CGFloat {
        (reduceMotion || isPresented) ? targetProgress : 0
    }

    private var ringColor: Color {
        LidPopPalette.batteryColor(percent: percent, charging: charging)
    }

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.10), lineWidth: 3.8)
                Circle()
                    .trim(from: 0, to: displayedProgress)
                    .stroke(ringColor, style: StrokeStyle(lineWidth: 3.8, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(
                        (reduceMotion || !isPresented) ? nil : LidPopMotion.easeDampingRing,
                        value: displayedProgress
                    )

                Text(percent.map { "\($0)%" } ?? "-")
                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                    .modifier(NumericContentModifier())
            }
            .frame(width: 46, height: 46)

            HStack(spacing: 2) {
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                if charging {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(LidPopPalette.batteryGreen)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .opacity(dimmed ? 0.45 : 1.0)
    }
}

// MARK: - 头戴式横向宽体电量卡

private struct OverEarBatteryWideCard: View {
    let percent: UInt8?
    let charging: Bool
    let isPresented: Bool
    let reduceMotion: Bool
    let language: AppLanguage

    private var targetProgress: CGFloat {
        guard let p = percent else { return 0 }
        return CGFloat(min(100, Int(p))) / 100.0
    }

    /// 圆环与进度条直接由当前电量与呈现状态派生，避免与文本状态脱节
    private var displayedProgress: CGFloat {
        (reduceMotion || isPresented) ? targetProgress : 0
    }

    private var ringColor: Color {
        LidPopPalette.batteryColor(percent: percent, charging: charging)
    }

    var body: some View {
        let _ = language
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.10), lineWidth: 4.2)
                Circle()
                    .trim(from: 0, to: displayedProgress)
                    .stroke(ringColor, style: StrokeStyle(lineWidth: 4.2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(
                        (reduceMotion || !isPresented) ? nil : LidPopMotion.easeDampingRing,
                        value: displayedProgress
                    )
                Text(percent.map { "\($0)%" } ?? "-")
                    .font(.system(size: 12, weight: .bold).monospacedDigit())
                    .modifier(NumericContentModifier())
            }
            .frame(width: 48, height: 48)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(L10n.t("popup.battery.headphone_remaining"))
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    if charging {
                        Label(L10n.t("popup.battery.charging"), systemImage: "bolt.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(LidPopPalette.batteryGreen)
                    } else if let p = percent, p <= 20 {
                        Text(L10n.t("popup.battery.low"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(LidPopPalette.batteryRed)
                    }
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.08))
                        Capsule()
                            .fill(ringColor.opacity(0.85))
                            .frame(width: geo.size.width * displayedProgress)
                            .animation(
                                (reduceMotion || !isPresented) ? nil : LidPopMotion.easeDampingRing,
                                value: displayedProgress
                            )
                    }
                }
                .frame(height: 5)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
