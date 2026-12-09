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
        let view = SettingsView(state: state)
        let host = NSHostingController(rootView: view)
        let w = NSWindow(contentViewController: host)
        w.title = "LidPop 设置与校准"
        w.setContentSize(NSSize(width: 520, height: 520))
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

    @State private var fastRssi: Int = -46
    @State private var normalRssi: Int = -56
    @State private var windowPackets: Int = 3
    @State private var windowMaxMs: Int = 2500
    @State private var dismissSecs: Int = 6
    @State private var cooldownSecs: Int = 25
    @State private var absenceSecs: Int = 7
    @State private var hostMac: String = ""
    @State private var saveHint: String = ""

    @State private var selectedNearbyId: String = ""
    @State private var selectedPairedAddr: String = ""
    @State private var screenMode: PopupScreenMode = PopupScreenMode.current

    var body: some View {
        TabView(selection: $state.preferredSettingsTab) {
            calibrationTab
                .tag(0)
                .tabItem { Label("近场校准", systemImage: "dot.radiowaves.left.and.right") }
            bindingsTab
                .tag(1)
                .tabItem { Label("设备绑定", systemImage: "link") }
        }
        .padding(16)
        .frame(width: 520, height: 550)
        .onAppear {
            loadFromRuntime()
            screenMode = PopupScreenMode.current
            state.refreshBindings()
            applyPreselectedNearby()
        }
        .onChange(of: state.preselectedNearbyIdForBinding) { _ in
            applyPreselectedNearby()
        }
    }

    private var calibrationTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("实时附近信号（点击保存后热更新）")
                .font(.subheadline.bold())

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(state.sortedNearbyDevices, id: \.id) { dev in
                        let rssi = dev.rssi ?? -100
                        HStack {
                            Text(dev.name)
                                .font(.caption.bold())
                                .frame(width: 140, alignment: .leading)
                                .lineLimit(1)
                            ProgressView(value: Double(max(0, min(100, rssi + 100))), total: 70)
                                .tint(rssi >= fastRssi ? .green : (rssi >= normalRssi ? .accentColor : .gray))
                            Text("\(rssi) dBm")
                                .font(.caption.monospacedDigit())
                                .frame(width: 58, alignment: .trailing)
                        }
                    }
                }
            }
            .frame(height: 120)
            .padding(8)
            .background(Color.secondary.opacity(0.08))
            .cornerRadius(8)

            Form {
                Stepper("强信号快弹阈值: \(fastRssi) dBm", value: $fastRssi, in: -80 ... -20)
                Stepper("普通触发阈值: \(normalRssi) dBm", value: $normalRssi, in: -90 ... -30)
                Stepper("普通通道包数: \(windowPackets) 包", value: $windowPackets, in: 1 ... 10)
                Stepper("确认窗口时长: \(windowMaxMs) ms", value: $windowMaxMs, in: 500 ... 10000, step: 250)
                Stepper("弹窗自动消失: \(dismissSecs) 秒", value: $dismissSecs, in: 2 ... 30)
                Stepper("弹窗冷却时间: \(cooldownSecs) 秒", value: $cooldownSecs, in: 5 ... 120)
                Stepper("离场解锁时间: \(absenceSecs) 秒", value: $absenceSecs, in: 3 ... 30)
                Picker("弹窗显示屏幕:", selection: $screenMode) {
                    ForEach(PopupScreenMode.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .onChange(of: screenMode) { newMode in
                    PopupScreenMode.current = newMode
                }
                TextField("本机蓝牙地址（可选）:", text: $hostMac)
            }

            HStack {
                if !saveHint.isEmpty {
                    Text(saveHint).font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Button("恢复默认") {
                    fastRssi = -46
                    normalRssi = -56
                    windowPackets = 3
                    windowMaxMs = 2500
                    dismissSecs = 6
                    cooldownSecs = 25
                    absenceSecs = 7
                }
                Button("保存并热更新") {
                    saveToRuntime()
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var bindingsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("手动绑定（解决改名耳机或同款多副区分）")
                    .font(.subheadline.bold())
                Text("像自定义名称的 Beats / AirPods，绑定一次就能关联实时电量并一键切输出")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            HStack {
                Picker("广播设备", selection: $selectedNearbyId) {
                    Text("请选择…").tag("")
                    ForEach(state.sortedNearbyDevices, id: \.id) { d in
                        Text("\(d.name) (\(d.rssi.map { "\($0)dBm" } ?? "-"))").tag(d.id)
                    }
                }
                Picker("系统已配对", selection: $selectedPairedAddr) {
                    Text("请选择…").tag("")
                    ForEach(state.sortedPairedDevices, id: \.address) { p in
                        Text(p.name).tag(p.address)
                    }
                }
                Button("绑定") {
                    guard !selectedNearbyId.isEmpty,
                          let paired = state.pairedDevices.first(where: { $0.address == selectedPairedAddr }) else {
                        return
                    }
                    state.bindDevice(deviceId: selectedNearbyId, pairedAddress: paired.address, pairedName: paired.name)
                }
                .disabled(selectedNearbyId.isEmpty || selectedPairedAddr.isEmpty)
            }

            Divider()

            Text("已保存绑定 (\(state.bindings.count))")
                .font(.subheadline.bold())

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(state.bindings, id: \.deviceId) { b in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(b.pairedName).font(.callout.bold())
                                Text("\(b.deviceId) ↔ \(b.pairedAddress)")
                                    .font(.caption2.monospaced())
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button("解绑") {
                                state.unbindDevice(deviceId: b.deviceId)
                            }
                            .controlSize(.small)
                        }
                        .padding(6)
                        .background(Color.secondary.opacity(0.08))
                        .cornerRadius(6)
                    }
                }
            }
            .frame(height: 260)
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

    private func saveToRuntime() {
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
        saveHint = state.saveConfig(cfg) ? "已热更新并保存" : "保存失败，请检查 MAC 格式"
    }
}
