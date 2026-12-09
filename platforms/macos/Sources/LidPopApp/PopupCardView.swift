import LidPopFFI
import SwiftUI

/// 能力驱动弹窗卡片：只读取 `device.capabilities` 与状态字段渲染，不允许按品牌写分支
struct PopupCardView: View {
    let device: FfiHeadphoneState
    @ObservedObject var state: AppState
    @State private var appeared = false
    @Namespace private var ancNamespace

    private var pairedMatch: FfiPairedDevice? {
        state.matchedPaired(for: device)
    }

    private var displayTitle: String {
        pairedMatch?.name ?? device.name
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

    var body: some View {
        VStack(spacing: 11) {
            // 顶部：设备名 + 绑定入口 + 关闭按钮
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayTitle)
                        .font(.headline)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(device.connection == .connected ? Color.green : Color.secondary.opacity(0.55))
                            .frame(width: 6, height: 6)
                        Text(device.connection == .connected ? "已连本机" : "在附近")
                            .font(.caption2)
                            .foregroundColor(device.connection == .connected ? .green : .secondary)
                        if pairedMatch != nil && pairedMatch?.name != device.name {
                            Text("· \(device.name)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        if let rssi = device.rssi {
                            Text("· \(rssi) dBm")
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                        if let wearText = wearLabel(device.wear) {
                            Text("· \(wearText)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                Spacer()
                if pairedMatch == nil && !device.id.hasPrefix("preview:") {
                    Button {
                        state.openSettingsForBinding(nearbyDeviceId: device.id)
                    } label: {
                        Label("绑定", systemImage: "link")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.accentColor.opacity(0.16))
                            .foregroundColor(.accentColor)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("把这副耳机绑定到系统已配对列表，方便改名后准确识别")
                }
                Button {
                    state.dismissActivePopup(deviceId: device.id)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundColor(.secondary.opacity(0.85))
                }
                .buttonStyle(.plain)
            }

            // 中部视觉主区：柔和氛围背板 + 悬浮呼吸耳机动效
            HeadphoneHeroView(
                isOverEar: device.capabilities.formFactor == .overEarSingle,
                noiseMode: device.noiseControl?.mode,
                isCharging: isAnyCharging,
                appeared: appeared
            )
            .padding(.vertical, 2)

            // 电量区：头戴式单电量 vs TWS 左/右/盒三段
            batterySection
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 6)
                .animation(.easeOut(duration: 0.28).delay(0.06), value: appeared)

            // 降噪区：完全按 DeviceCapabilities 决定是否显示及如何显示
            noiseControlSection
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 8)
                .animation(.easeOut(duration: 0.28).delay(0.10), value: appeared)

            // 内联错误提示条（例如双连手机占用 RFCOMM 24 通道时直接告诉用户原因）
            if let err = state.activePopupError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundColor(.orange)
                    Text(err)
                        .font(.caption2)
                        .foregroundColor(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.16))
                .cornerRadius(8)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            // 底部主操作按钮
            Button {
                if device.connection == .connected {
                    let hint = pairedMatch?.address ?? device.classicMac ?? device.name
                    state.switchAudioOutput(hint: hint)
                    state.dismissActivePopup(deviceId: device.id)
                } else {
                    let target = pairedMatch?.address ?? device.id
                    state.connectAndSwitchOutput(target: target, label: displayTitle)
                }
            } label: {
                HStack(spacing: 6) {
                    if isConnecting {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(isConnecting
                         ? "正在连接…"
                         : (device.connection == .connected ? "切换为默认输出" : "连接并切输出"))
                        .font(.callout.bold())
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(isConnecting)
        }
        .padding(16)
        .frame(width: 332, height: 326)
        .onAppear { appeared = true }
        .onChange(of: device.id) { _ in
            appeared = false
            withAnimation(.spring(response: 0.42, dampingFraction: 0.72)) {
                appeared = true
            }
        }
    }

    @ViewBuilder
    private var batterySection: some View {
        if device.capabilities.formFactor == .overEarSingle {
            HStack(spacing: 8) {
                BatteryPill(label: "电量", value: device.battery.single, charging: device.battery.chargingSingle)
            }
        } else {
            HStack(spacing: 8) {
                BatteryPill(label: "左耳", value: device.battery.left, charging: device.battery.chargingLeft)
                BatteryPill(label: "右耳", value: device.battery.right, charging: device.battery.chargingRight)
                BatteryPill(label: "充电盒", value: device.battery.caseBox, charging: device.battery.chargingCase)
            }
        }
    }

    @ViewBuilder
    private var noiseControlSection: some View {
        if let nc = device.capabilities.noiseControl {
            switch device.capabilities.controlTransport {
            case .none:
                EmptyView()
            case .l2cap, .rfcomm, .bleGatt:
                HStack(spacing: 4) {
                    ForEach(Array(nc.modes.enumerated()), id: \.offset) { _, cap in
                        let active = device.noiseControl?.mode == cap.mode
                        Button {
                            let target = pairedMatch?.address ?? device.classicMac ?? device.id
                            state.setNoiseMode(target: target, label: displayTitle, mode: cap.mode)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: modeSymbol(cap.mode))
                                    .font(.caption2)
                                Text(modeLabel(cap.mode))
                                    .font(.caption.bold())
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background {
                                if active {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Color.accentColor.opacity(0.22))
                                        .matchedGeometryEffect(id: "anc-pill", in: ancNamespace)
                                }
                            }
                            .foregroundColor(active ? .accentColor : .primary.opacity(0.85))
                        }
                        .buttonStyle(.plain)
                    }
                    if isSwitchingNoise {
                        ProgressView()
                            .controlSize(.mini)
                            .padding(.trailing, 4)
                    }
                }
                .padding(3)
                .background(Color.primary.opacity(0.06))
                .cornerRadius(10)
                .animation(.spring(response: 0.30, dampingFraction: 0.78), value: device.noiseControl?.mode)
            }
        }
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

    private func modeLabel(_ m: FfiAncMode) -> String {
        switch m {
        case .off: return "关闭"
        case .noiseCancellation: return "降噪"
        case .transparency: return "通透"
        case .adaptive: return "自适应"
        case .custom(let name): return name
        }
    }

    private func modeSymbol(_ m: FfiAncMode) -> String {
        switch m {
        case .off: return "speaker.wave.1"
        case .noiseCancellation: return "ear.badge.checkmark"
        case .transparency: return "wave.3.right"
        case .adaptive: return "sparkles"
        case .custom: return "slider.horizontal.3"
        }
    }
}

/// 居中视觉主图：带柔和氛围光晕、弹性入场和轻柔悬浮呼吸感
private struct HeadphoneHeroView: View {
    let isOverEar: Bool
    let noiseMode: FfiAncMode?
    let isCharging: Bool
    let appeared: Bool

    @State private var floatUp = false

    private var accentColor: Color {
        if isCharging { return .green }
        switch noiseMode {
        case .noiseCancellation: return .indigo
        case .transparency: return .teal
        case .adaptive: return .blue
        default: return .accentColor
        }
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [accentColor.opacity(0.24), accentColor.opacity(0.0)],
                        center: .center,
                        startRadius: 4,
                        endRadius: 52
                    )
                )
                .frame(width: 104, height: 104)
                .scaleEffect(floatUp ? 1.05 : 0.94)
                .animation(.easeInOut(duration: 2.6).repeatForever(autoreverses: true), value: floatUp)

            Image(systemName: isOverEar ? "headphones" : "airpodspro")
                .font(.system(size: 50, weight: .light))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(accentColor, .primary)
                .scaleEffect(appeared ? 1.0 : 0.72)
                .opacity(appeared ? 1.0 : 0.0)
                .offset(y: (appeared ? 0 : 12) + (floatUp ? -2.5 : 2.5))
                .animation(.spring(response: 0.46, dampingFraction: 0.68), value: appeared)
                .animation(.easeInOut(duration: 2.6).repeatForever(autoreverses: true), value: floatUp)

            if isCharging {
                Image(systemName: "bolt.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.white, .green)
                    .offset(x: 28, y: 20)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .frame(height: 82)
        .onAppear { floatUp = true }
    }
}

private struct BatteryPill: View {
    let label: String
    let value: UInt8?
    let charging: Bool

    private var barColor: Color {
        if charging { return .green }
        if let v = value, v <= 20 { return .red }
        return .accentColor
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 2) {
                Text(value.map { "\($0)%" } ?? "-")
                    .font(.callout.bold().monospacedDigit())
                if charging {
                    Image(systemName: "bolt.fill")
                        .font(.caption2)
                        .foregroundColor(.green)
                }
            }
            Text(label)
                .font(.caption2)
                .foregroundColor(.secondary)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))
                    if let v = value {
                        Capsule()
                            .fill(barColor.opacity(0.85))
                            .frame(width: geo.size.width * CGFloat(min(100, Int(v))) / 100.0)
                            .animation(.easeInOut(duration: 0.35), value: v)
                    }
                }
            }
            .frame(height: 3.5)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.06))
        .cornerRadius(10)
    }
}
