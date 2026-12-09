import HalBridge
import LidPopFFI
import SwiftUI

@main
struct LidPopApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        MenuBarExtra("LidPop", systemImage: "airpodspro") {
            MenuContentView(state: state)
                .frame(width: 360)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuContentView: View {
    @ObservedObject var state: AppState
    @State private var showNearby = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 顶部状态与当前音频路由
            HStack {
                Text("LidPop")
                    .font(.headline)
                Spacer()
                Text(state.statusMessage)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .help(state.statusMessage)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("默认输出：\(state.defaultOutput)")
                        .font(.caption)
                    Spacer()
                    Button("切回扬声器") {
                        state.switchToBuiltInSpeaker()
                    }
                    .controlSize(.mini)
                }
                Text("默认输入：\(state.defaultInput)（切输出不改输入）")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.1))
            .cornerRadius(8)

            Divider()

            // 主区域：我的已配对设备置顶
            HStack {
                Text("我的设备 (\(state.pairedDevices.count))")
                    .font(.subheadline.bold())
                Spacer()
                Button("刷新") {
                    state.refreshPaired()
                }
                .controlSize(.small)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(state.sortedPairedDevices, id: \.address) { p in
                        let adv = state.matchedNearby(for: p)
                        let native = state.nativeStates[AppState.normMac(p.address)]
                        let displayBattery = adv?.battery ?? native?.battery
                        let displayWear = adv?.wear ?? native?.wear
                        let activeMode = adv?.noiseControl?.mode ?? native?.noiseControl?.mode
                        let modes = ancModes(paired: p, adv: adv, native: native)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(p.connected ? Color.green : Color.gray.opacity(0.4))
                                    .frame(width: 7, height: 7)
                                Text(p.name).font(.callout.bold())
                                Spacer()
                                if let wear = formatWear(displayWear) {
                                    Text(wear)
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                                if let rssi = adv?.rssi {
                                    Text("\(rssi) dBm")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                            }

                            if let bat = displayBattery {
                                Text(formatBattery(bat))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            } else {
                                Text(p.address)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }

                            HStack(spacing: 6) {
                                Button("连接并切输出") {
                                    state.connectAndSwitchOutput(target: p.address, label: p.name)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)

                                Button("切输出") {
                                    state.switchAudioOutput(hint: p.address)
                                }
                                .controlSize(.mini)

                                ForEach(modes, id: \.self) { m in
                                    Button(shortModeLabel(m)) {
                                        state.setNoiseMode(target: p.address, label: p.name, mode: m)
                                    }
                                    .tint(activeMode == m ? .accentColor : nil)
                                    .controlSize(.mini)
                                }
                            }
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.08))
                        .cornerRadius(6)
                    }
                }
            }
            .frame(height: 250)

            Divider()

            // 次要区域：附近广播默认收起，避免办公室大量陌生设备挡住自己设备
            DisclosureGroup("附近广播 (\(state.nearbyDevices.count))", isExpanded: $showNearby) {
                if state.nearbyDevices.isEmpty {
                    Text("暂未收到附近耳机广播")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.vertical, 4)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(state.sortedNearbyDevices, id: \.id) { dev in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(dev.name).font(.caption.bold())
                                        Text(formatBattery(dev.battery))
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    if let rssi = dev.rssi {
                                        Text("\(rssi) dBm")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                    if state.matchedPaired(for: dev) == nil {
                                        Button("绑定") {
                                            state.openSettingsForBinding(nearbyDeviceId: dev.id)
                                        }
                                        .controlSize(.mini)
                                    }
                                    Button("连接") {
                                        state.connectAndSwitchOutput(target: dev.id, label: dev.name)
                                    }
                                    .controlSize(.mini)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .frame(height: 150)
                }
            }
            .font(.subheadline.bold())

            if !state.logs.isEmpty {
                Divider()
                Text("最近日志")
                    .font(.caption.bold())
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(state.logs, id: \.self) { line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .foregroundColor(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 76)
            }

            Divider()

            HStack(spacing: 6) {
                Button("测试弹窗") {
                    state.previewPopup()
                }
                .controlSize(.small)
                Button("设置与校准") {
                    state.openSettings()
                }
                .controlSize(.small)
                Button("日志") {
                    NSWorkspace.shared.open(LidPopLogger.logURL)
                }
                .controlSize(.small)
                Spacer()
                Button("退出") {
                    state.stopAndQuit()
                }
                .controlSize(.small)
            }
        }
        .padding(12)
    }

    private func ancModes(
        paired: FfiPairedDevice,
        adv: FfiHeadphoneState?,
        native: FfiStatePatch?
    ) -> [FfiAncMode] {
        if let caps = adv?.capabilities.noiseControl {
            return caps.modes.map(\.mode)
        }
        if paired.connected, paired.vendorId == 0x004C, native?.noiseControl != nil {
            return [.off, .noiseCancellation, .transparency]
        }
        let low = paired.name.lowercased()
        if low.contains("redmi") || low.contains("xiaomi") || low.contains("buds") {
            return [.off, .noiseCancellation, .transparency]
        }
        return []
    }

    private func shortModeLabel(_ m: FfiAncMode) -> String {
        switch m {
        case .off: return "关"
        case .noiseCancellation: return "降噪"
        case .transparency: return "通透"
        case .adaptive: return "自适应"
        case .custom(let s): return s
        }
    }

    private func formatWear(_ w: FfiWearState?) -> String? {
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

    private func formatBattery(_ b: FfiBatteryInfo) -> String {
        if let s = b.single {
            return "电量 \(s)%\(b.chargingSingle ? " (充电中)" : "")"
        }
        let fmt: (UInt8?, Bool) -> String = { v, c in
            guard let v else { return "-" }
            return "\(v)%\(c ? "(充)" : "")"
        }
        return "左 \(fmt(b.left, b.chargingLeft))  右 \(fmt(b.right, b.chargingRight))  盒 \(fmt(b.caseBox, b.chargingCase))"
    }
}
