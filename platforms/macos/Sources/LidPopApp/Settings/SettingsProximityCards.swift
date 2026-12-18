import AppKit
import LidPopFFI
import SwiftUI

// 设置页「近场校准」分区：实时信号监测、触发阈值与确认策略、弹窗节奏

// MARK: - 上半区：实时附近信号监测（分区可视化）

struct SignalMonitorCard: View {
    @ObservedObject var state: AppState
    let fastRssi: Int
    let normalRssi: Int

    @State private var isMonitorPaused: Bool = false
    @State private var frozenSnapshot: [FfiHeadphoneState] = []

    private var monitoredDevices: [FfiHeadphoneState] {
        isMonitorPaused ? frozenSnapshot : state.sortedNearbyDevices
    }

    var body: some View {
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
                                Text(state.displayName(for: dev))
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
        .settingsCardChrome()
    }

    private func zoneMeta(for rssi: Int) -> (label: String, color: Color) {
        if rssi >= fastRssi {
            return (L10n.t("settings.monitor.zone.fast"), LidPopPalette.batteryGreen)
        } else if rssi >= normalRssi {
            return (L10n.t("settings.monitor.zone.trigger"), Color.accentColor)
        } else {
            return (L10n.t("settings.monitor.zone.ignore"), Color.secondary)
        }
    }
}

// MARK: - 下半区左卡：信号阈值与确认策略

struct ThresholdPolicyCard: View {
    @Binding var fastRssi: Int
    @Binding var normalRssi: Int
    @Binding var windowPackets: Int
    @Binding var windowMaxMs: Int

    var body: some View {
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
        .settingsCardChrome()
    }
}

// MARK: - 下半区右卡：弹窗节奏与显示偏好

struct RhythmAndDisplayCard: View {
    @Binding var dismissSecs: Int
    @Binding var cooldownSecs: Int
    @Binding var absenceSecs: Int
    @Binding var screenMode: PopupScreenMode
    @Binding var hostMac: String

    var body: some View {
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
        .settingsCardChrome()
    }
}

// MARK: - 卡片统一底板

private extension View {
    /// 设置页卡片的半透明底色、描边与焦点环处理
    func settingsCardChrome() -> some View {
        self
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .modifier(FocusRingHiddenModifier())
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
