import LidPopFFI
import SwiftUI

/// 能力驱动弹窗卡片：只读取 `device.capabilities` 与状态字段渲染，不允许按品牌写分支
struct PopupCardView: View {
    @ObservedObject var model: ActivePopupModel
    @ObservedObject var state: AppState

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var flipTrigger: Int = 0
    @State private var continuousSpin: Bool = false

    private var reduceMotion: Bool {
        state.motionPreference.shouldReduceMotion(systemReduceMotion: systemReduceMotion)
    }

    private var device: FfiHeadphoneState {
        model.device
    }

    private var pairedMatch: FfiPairedDevice? {
        state.matchedPaired(for: device)
    }

    private var displayTitle: String {
        pairedMatch?.name ?? device.name
    }

    private var isPreviewDevice: Bool {
        device.id.hasPrefix("preview:")
    }

    private var isConnecting: Bool {
        state.pendingConnectDevice == device.id || state.pendingConnectDevice == pairedMatch?.address
    }

    private var isSwitchingNoise: Bool {
        let target = device.classicMac ?? pairedMatch?.address ?? device.id
        return state.pendingNoiseDevice == target || state.pendingNoiseDevice == device.id
    }

    private var isAnyCharging: Bool {
        let b = device.battery
        return b.chargingLeft || b.chargingRight || b.chargingCase || b.chargingSingle
    }

    private var effectiveNoiseMode: FfiAncMode? {
        let targetMac = pairedMatch?.address ?? device.classicMac
        let native = targetMac.flatMap { state.nativeStates[AppState.normMac($0)] }
        return state.effectiveNoiseMode(
            deviceId: device.id,
            mac: targetMac,
            adv: device,
            native: native
        )
    }

    private var isCurrentDefaultOutput: Bool {
        if isPreviewDevice {
            return model.previewIsDefaultOutput
        }
        return state.isDefaultOutput(
            mac: pairedMatch?.address ?? device.classicMac,
            names: [displayTitle, device.name]
        )
    }

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 12) {
                // 顶部：设备名 + 状态胶囊 + 3D视角切换/更多/关闭
                headerSection

                // 中部 3D 视觉主舞台（开盖/升起/360°翻转/声学波纹）
                HeadphoneStageView(
                    formFactor: device.capabilities.formFactor,
                    noiseMode: effectiveNoiseMode,
                    isCharging: isAnyCharging,
                    isActive: model.isPresented,
                    appearanceToken: model.appearanceToken,
                    flipTrigger: flipTrigger,
                    continuousSpin: continuousSpin,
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
                PopupCountdownFooter(countdown: model.countdown)
            }
            .padding(.horizontal, 18)
            .padding(.top, 18)
            .padding(.bottom, 14)

            // 悬停跟随光标镜面高光层
            if !reduceMotion && model.isHoveredForParallax {
                let cx = 0.5 + model.hoverNormalizedPoint.x * 0.7
                let cy = 0.5 + model.hoverNormalizedPoint.y * 0.7
                RadialGradient(
                    colors: [
                        Color.white.opacity(colorScheme == .dark ? 0.12 : 0.28),
                        Color.clear
                    ],
                    center: UnitPoint(x: cx, y: cy),
                    startRadius: 4,
                    endRadius: 210
                )
                .allowsHitTesting(false)
                .transition(.opacity)
            }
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
        .rotation3DEffect(
            .degrees(reduceMotion ? 0 : Double(model.hoverNormalizedPoint.x) * 7.0),
            axis: (x: 0, y: 1, z: 0),
            perspective: 0.5
        )
        .rotation3DEffect(
            .degrees(reduceMotion ? 0 : Double(-model.hoverNormalizedPoint.y) * 7.0),
            axis: (x: 1, y: 0, z: 0),
            perspective: 0.5
        )
        .animation(.easeOut(duration: 0.25), value: model.hoverNormalizedPoint)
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
                            .fill(device.connection == .connected ? LidPopPalette.batteryGreen : Color.secondary.opacity(0.6))
                            .frame(width: 5.5, height: 5.5)
                        Text(device.connection == .connected ? "已连本机" : "在附近")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(device.connection == .connected ? LidPopPalette.batteryGreen : Color.secondary)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(
                        (device.connection == .connected ? LidPopPalette.batteryGreen : Color.secondary)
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

                    if let wearText = wearLabel(device.wear) {
                        Text("· \(wearText)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer(minLength: 4)

            HStack(spacing: 5) {
                if pairedMatch == nil && !isPreviewDevice {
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
                    .help("绑定到系统已配对设备")
                }

                // 3D 翻转 / 悬浮旋转切换按钮
                Button {
                    flipTrigger &+= 1
                    continuousSpin.toggle()
                } label: {
                    Image(systemName: continuousSpin ? "cube.fill" : "rotate.3d")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(
                            (continuousSpin ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.07)),
                            in: Circle()
                        )
                        .foregroundStyle(continuousSpin ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help("点击触发 360° 翻转 / 切换 3D 悬浮旋转")

                if !isPreviewDevice {
                    Menu {
                        Button("不再提示此设备", role: .destructive) {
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
                    .help("更多设备操作")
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
                .help("关闭弹窗")
            }
        }
    }

    // MARK: - 电量微仪表区

    @ViewBuilder
    private var batterySection: some View {
        if device.capabilities.formFactor == .overEarSingle {
            OverEarBatteryWideCard(
                percent: device.battery.single,
                charging: device.battery.chargingSingle,
                appearanceToken: model.appearanceToken,
                reduceMotion: reduceMotion
            )
        } else {
            let wear = device.wear
            let leftDimmed = (wear?.leftInEar == false && wear?.rightInEar == true)
            let rightDimmed = (wear?.rightInEar == false && wear?.leftInEar == true)

            HStack(spacing: 10) {
                BatteryRingTile(
                    label: "左耳",
                    percent: device.battery.left,
                    charging: device.battery.chargingLeft,
                    dimmed: leftDimmed,
                    appearanceToken: model.appearanceToken,
                    reduceMotion: reduceMotion
                )
                BatteryRingTile(
                    label: "右耳",
                    percent: device.battery.right,
                    charging: device.battery.chargingRight,
                    dimmed: rightDimmed,
                    appearanceToken: model.appearanceToken,
                    reduceMotion: reduceMotion
                )
                BatteryRingTile(
                    label: "充电盒",
                    percent: device.battery.caseBox,
                    charging: device.battery.chargingCase,
                    dimmed: false,
                    appearanceToken: model.appearanceToken,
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
                VStack(spacing: 5) {
                    AncSegmentedControl(
                        modes: modes,
                        activeMode: effectiveNoiseMode,
                        isSwitching: isSwitchingNoise,
                        compact: false
                    ) { selected in
                        let target = isPreviewDevice
                            ? device.id
                            : (pairedMatch?.address ?? device.classicMac ?? device.id)
                        state.setNoiseMode(
                            target: target,
                            label: displayTitle,
                            mode: selected,
                            deviceId: device.id
                        )
                    }

                    if let mode = effectiveNoiseMode {
                        Text(mode.subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .transition(.opacity)
                            .animation(.easeInOut(duration: 0.2), value: mode)
                    }
                }
            }
        }
    }

    // MARK: - 状态化主操作按钮

    private var primaryActionButton: some View {
        Button {
            if isPreviewDevice {
                withAnimation(LidPopMotion.springSnappy) {
                    state.togglePreviewOutput()
                }
                return
            }
            if isCurrentDefaultOutput {
                state.switchToBuiltInSpeaker()
            } else if device.connection == .connected {
                let hint = pairedMatch?.address ?? device.classicMac ?? device.name
                state.switchAudioOutput(hint: hint)
            } else {
                let target = pairedMatch?.address ?? device.id
                state.connectAndSwitchOutput(target: target, label: displayTitle)
            }
        } label: {
            HStack(spacing: 6) {
                if isConnecting {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在连接…")
                } else if isCurrentDefaultOutput {
                    Image(systemName: "checkmark.circle.fill")
                        .modifier(SymbolReplaceModifier())
                    Text("已是默认输出（点击切回扬声器）")
                } else if device.connection == .connected {
                    Image(systemName: "speaker.wave.2.fill")
                        .modifier(SymbolReplaceModifier())
                    Text("切换为默认输出")
                } else {
                    Image(systemName: "headphones")
                        .modifier(SymbolReplaceModifier())
                    Text("连接并切输出")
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
        case (true?, true?): return "佩戴中"
        case (true?, false?): return "左耳入耳"
        case (false?, true?): return "右耳入耳"
        case (true?, nil), (nil, true?): return "入耳中"
        case (false?, false?): return "未佩戴"
        default: return nil
        }
    }
}

// MARK: - 独立倒计时子视图（隔离 50ms 刷新，避免影响 3D 主舞台）

private struct PopupCountdownFooter: View {
    @ObservedObject var countdown: PopupCountdownModel

    var body: some View {
        Text(countdown.isHovered ? "已暂停自动关闭 · 移出后继续" : "\(countdown.remainingSeconds) 秒后自动收起 · 悬停可保持")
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
    let appearanceToken: Int
    let reduceMotion: Bool

    @State private var animatedProgress: CGFloat = 0

    private var targetProgress: CGFloat {
        guard let p = percent else { return 0 }
        return CGFloat(min(100, Int(p))) / 100.0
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
                    .trim(from: 0, to: animatedProgress)
                    .stroke(ringColor, style: StrokeStyle(lineWidth: 3.8, lineCap: .round))
                    .rotationEffect(.degrees(-90))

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
        .onAppear { drawRing(reset: true) }
        .onChange(of: appearanceToken) { _ in drawRing(reset: true) }
        .onChange(of: percent) { _ in drawRing(reset: false) }
    }

    private func drawRing(reset: Bool) {
        if reduceMotion {
            animatedProgress = targetProgress
            return
        }
        if reset {
            animatedProgress = 0
        }
        DispatchQueue.main.async {
            withAnimation(LidPopMotion.easeDampingRing) {
                animatedProgress = targetProgress
            }
        }
    }
}

// MARK: - 头戴式横向宽体电量卡

private struct OverEarBatteryWideCard: View {
    let percent: UInt8?
    let charging: Bool
    let appearanceToken: Int
    let reduceMotion: Bool

    @State private var animatedProgress: CGFloat = 0

    private var targetProgress: CGFloat {
        guard let p = percent else { return 0 }
        return CGFloat(min(100, Int(p))) / 100.0
    }

    private var ringColor: Color {
        LidPopPalette.batteryColor(percent: percent, charging: charging)
    }

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.10), lineWidth: 4.2)
                Circle()
                    .trim(from: 0, to: animatedProgress)
                    .stroke(ringColor, style: StrokeStyle(lineWidth: 4.2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text(percent.map { "\($0)%" } ?? "-")
                    .font(.system(size: 12, weight: .bold).monospacedDigit())
                    .modifier(NumericContentModifier())
            }
            .frame(width: 48, height: 48)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("耳机剩余电量")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    if charging {
                        Label("充电中", systemImage: "bolt.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(LidPopPalette.batteryGreen)
                    } else if let p = percent, p <= 20 {
                        Text("电量偏低")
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
                            .frame(width: geo.size.width * animatedProgress)
                    }
                }
                .frame(height: 5)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onAppear { drawRing(reset: true) }
        .onChange(of: appearanceToken) { _ in drawRing(reset: true) }
        .onChange(of: percent) { _ in drawRing(reset: false) }
    }

    private func drawRing(reset: Bool) {
        if reduceMotion {
            animatedProgress = targetProgress
            return
        }
        if reset {
            animatedProgress = 0
        }
        DispatchQueue.main.async {
            withAnimation(LidPopMotion.easeDampingRing) {
                animatedProgress = targetProgress
            }
        }
    }
}
