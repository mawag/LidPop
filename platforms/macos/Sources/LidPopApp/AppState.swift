import Foundation
import HalBridge
import LidPopFFI
import SwiftUI

private final class ListenerBridge: FfiEventListener {
    private let handler: @Sendable (FfiEngineEvent) -> Void

    init(_ handler: @escaping @Sendable (FfiEngineEvent) -> Void) {
        self.handler = handler
    }

    func onEvent(event: FfiEngineEvent) {
        handler(event)
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var nearbyDevices: [FfiHeadphoneState] = []
    @Published var pairedDevices: [FfiPairedDevice] = []
    @Published var defaultOutput: String = "-"
    @Published var defaultInput: String = "-"
    @Published var isScanning: Bool = false
    @Published var statusMessage: String = "正在初始化…"
    @Published var logs: [String] = []
    @Published var bindings: [FfiDeviceBinding] = []
    @Published var nativeStates: [String: FfiStatePatch] = [:]
    @Published var activePopupError: String? = nil
    @Published var pendingNoiseDevice: String? = nil
    @Published var pendingConnectDevice: String? = nil
    @Published var preferredSettingsTab: Int = 0
    @Published var preselectedNearbyIdForBinding: String? = nil

    private let hal = MacPlatformHal()
    private var runtime: LidPopRuntime?
    private let popupController = PopupWindowController()
    private let settingsController = SettingsWindowController()
    private var errorClearGeneration: UInt64 = 0

    init() {
        LidPopLogger.log("APP", "================ LidPop 启动 ================")
        refreshAudioNames()
        LidPopLogger.log("APP", "当前默认输出=\(defaultOutput) 默认输入=\(defaultInput) 日志=\(LidPopLogger.logURL.path)")
        setupRuntime()
    }

    private func setupRuntime() {
        let listener = ListenerBridge { [weak self] event in
            DispatchQueue.main.async {
                self?.handleEngineEvent(event)
            }
        }
        do {
            let rt = try LidPopRuntime(configDir: nil, hal: hal, listener: listener)
            self.runtime = rt

            // 若尚未配置本机蓝牙尾号，尝试读取本机地址写入配置，方便识别耳机是否已连本机
            var cfg = rt.getConfig()
            if cfg.localHostMac == nil, let hostMac = hal.classic.localHostAddress() {
                cfg.localHostMac = hostMac
                try? rt.updateConfig(config: cfg)
                appendLog("已写入本机蓝牙地址: \(hostMac)")
            }

            refreshPaired()
            refreshBindings()
            try rt.start()
            isScanning = true
            statusMessage = "扫描中"
            appendLog("BLE 扫描已启动")
        } catch {
            statusMessage = "初始化失败: \(error.localizedDescription)"
            appendLog("错误: \(error.localizedDescription)")
        }
    }

    func refreshAudioNames() {
        defaultOutput = hal.coreAudio.defaultOutputDeviceName()
        defaultInput = hal.coreAudio.defaultInputDeviceName()
    }

    func refreshPaired() {
        guard let rt = self.runtime else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let list = (try? rt.listPairedDevices()) ?? []
            var patches: [String: FfiStatePatch] = [:]
            for dev in list where dev.connected && dev.vendorId == 0x004C {
                if let patch = rt.refreshNativeState(deviceIdOrAddress: dev.address) {
                    patches[Self.normMac(dev.address)] = patch
                }
            }
            DispatchQueue.main.async {
                self?.pairedDevices = list
                for (k, v) in patches {
                    self?.nativeStates[k] = v
                }
                self?.refreshAudioNames()
            }
        }
    }

    nonisolated static func normMac(_ addr: String) -> String {
        addr.lowercased().replacingOccurrences(of: "-", with: ":")
    }

    func connectAndSwitchOutput(target: String, label: String) {
        guard let rt = self.runtime else { return }
        clearPopupError()
        pendingConnectDevice = target
        statusMessage = "正在连接 \(label)…"
        let inputBefore = hal.coreAudio.defaultInputDeviceName()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let name = try rt.connect(deviceIdOrAddress: target)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingConnectDevice = nil
                    self.clearPopupError()
                    self.refreshAudioNames()
                    let inputAfter = self.defaultInput
                    self.statusMessage = "已连接并切输出到 \(name)"
                    self.appendLog("连接并切输出: \(name)（输入保持不变: \(inputBefore) -> \(inputAfter)）")
                    self.refreshPaired()
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingConnectDevice = nil
                    let friendly = self.friendlyErrorMessage(error, action: "连接")
                    self.statusMessage = friendly
                    self.showPopupError(friendly)
                    self.appendLog("连接失败(\(label)): \(error.localizedDescription)")
                }
            }
        }
    }

    func switchAudioOutput(hint: String) {
        guard let rt = self.runtime else { return }
        clearPopupError()
        let inputBefore = hal.coreAudio.defaultInputDeviceName()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try rt.setAudioOutput(deviceHint: hint)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.clearPopupError()
                    self.refreshAudioNames()
                    let inputAfter = self.defaultInput
                    self.statusMessage = "已切输出到 \(hint)"
                    self.appendLog("切输出: \(self.defaultOutput)（输入保持: \(inputBefore) -> \(inputAfter)）")
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    let friendly = self.friendlyErrorMessage(error, action: "切输出")
                    self.statusMessage = friendly
                    self.showPopupError(friendly)
                    self.appendLog("切输出失败(\(hint)): \(error.localizedDescription)")
                }
            }
        }
    }

    func setNoiseMode(target: String, label: String, mode: FfiAncMode) {
        guard let rt = self.runtime else { return }
        clearPopupError()
        pendingNoiseDevice = target
        statusMessage = "正在切换 \(label) 降噪…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try rt.setNoiseMode(deviceIdOrAddress: target, mode: mode)
                let refreshed = rt.refreshNativeState(deviceIdOrAddress: target)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingNoiseDevice = nil
                    self.clearPopupError()
                    if let refreshed {
                        self.nativeStates[Self.normMac(target)] = refreshed
                    }
                    self.statusMessage = "已请求切换降噪: \(label)"
                    self.appendLog("已请求切换降噪(\(label)): \(mode)")
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingNoiseDevice = nil
                    let friendly = self.friendlyErrorMessage(error, action: "降噪切换")
                    self.statusMessage = friendly
                    self.showPopupError(friendly)
                    self.appendLog("降噪失败(\(label)): \(error.localizedDescription)")
                }
            }
        }
    }

    func openSettingsForBinding(nearbyDeviceId: String) {
        preferredSettingsTab = 1
        preselectedNearbyIdForBinding = nearbyDeviceId
        settingsController.show(state: self)
    }

    private func showPopupError(_ msg: String) {
        errorClearGeneration &+= 1
        let gen = errorClearGeneration
        activePopupError = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            guard let self, self.errorClearGeneration == gen else { return }
            self.activePopupError = nil
        }
    }

    private func clearPopupError() {
        errorClearGeneration &+= 1
        activePopupError = nil
    }

    private func friendlyErrorMessage(_ error: Error, action: String) -> String {
        let raw = error.localizedDescription
        if raw.contains("Ambiguous") || raw.contains("多台") || raw.contains("未在已配对") {
            return "\(action)失败：未找到唯一配对设备，请点右上角「绑定」关联一次"
        }
        if raw.contains("双连") || raw.contains("占用") {
            return raw
        }
        return "\(action)失败: \(raw)"
    }

    func stopAndQuit() {
        runtime?.stop()
        NSApplication.shared.terminate(nil)
    }

    func openSettings() {
        settingsController.show(state: self)
    }

    func dismissActivePopup(deviceId: String) {
        popupController.dismiss(deviceId: deviceId)
        runtime?.dismissPopup(deviceId: deviceId, reason: .userClosed)
    }

    func previewPopup() {
        let candidate = sortedPairedDevices.compactMap { matchedNearby(for: $0) }.first
            ?? sortedNearbyDevices.first
            ?? FfiHeadphoneState(
                id: "preview:redmi",
                name: "Redmi Buds 5 Pro（预览）",
                brand: "xiaomi",
                modelId: "0x506C",
                connection: .nearbyAdvertised,
                rssi: -45,
                lidOpen: nil,
                battery: FfiBatteryInfo(
                    left: 90,
                    right: 85,
                    caseBox: 95,
                    single: nil,
                    chargingLeft: true,
                    chargingRight: true,
                    chargingCase: false,
                    chargingSingle: false
                ),
                wear: nil,
                noiseControl: FfiNoiseControlState(mode: .noiseCancellation, level: nil, activeToggles: []),
                toggles: [],
                capabilities: FfiDeviceCapabilities(
                    formFactor: .twsWithCase,
                    hasLidEvent: false,
                    hasWearDetection: false,
                    noiseControl: FfiNoiseControlCapability(modes: [
                        FfiModeCapability(mode: .off, level: nil, subToggles: []),
                        FfiModeCapability(mode: .noiseCancellation, level: nil, subToggles: []),
                        FfiModeCapability(mode: .transparency, level: nil, subToggles: []),
                    ]),
                    toggles: [],
                    controlTransport: .rfcomm(serviceUuid: "0000fd2d-0000-1000-8000-00805f9b34fb", fallbackChannel: 24)
                ),
                animationPath: nil,
                lastSeenMs: 0,
                classicMac: nil,
                connectedHostTail: nil
            )
        popupController.show(device: candidate, state: self)
    }

    func switchToBuiltInSpeaker() {
        switchAudioOutput(hint: "扬声器")
    }

    func loadConfig() -> FfiAppConfig? {
        runtime?.getConfig()
    }

    func saveConfig(_ cfg: FfiAppConfig) -> Bool {
        guard let rt = runtime else { return false }
        do {
            try rt.updateConfig(config: cfg)
            appendLog("配置已热更新: fast=\(cfg.proximity.fastTriggerRssiDbm) normal=\(cfg.proximity.normalTriggerRssiDbm)")
            return true
        } catch {
            appendLog("保存配置失败: \(error.localizedDescription)")
            return false
        }
    }

    func refreshBindings() {
        bindings = runtime?.listBindings() ?? []
    }

    func bindDevice(deviceId: String, pairedAddress: String, pairedName: String) {
        try? runtime?.bindDevice(deviceId: deviceId, pairedAddress: pairedAddress, pairedName: pairedName)
        refreshBindings()
        appendLog("已绑定: \(deviceId) ↔ \(pairedName)")
    }

    func unbindDevice(deviceId: String) {
        try? runtime?.unbindDevice(deviceId: deviceId)
        refreshBindings()
        appendLog("已解绑: \(deviceId)")
    }

    /// 已连接的设备排前面，其次按名字排序
    var sortedPairedDevices: [FfiPairedDevice] {
        pairedDevices.sorted { a, b in
            if a.connected != b.connected {
                return a.connected && !b.connected
            }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    /// 附近广播按 RSSI 从强到弱排序
    var sortedNearbyDevices: [FfiHeadphoneState] {
        nearbyDevices.sorted { ($0.rssi ?? -127) > ($1.rssi ?? -127) }
    }

    /// 把已配对设备和附近广播里的同一台设备对上，方便直接显示实时电量
    /// 优先级：classicMac 精确匹配 -> bindings 手动绑定 -> 设备名称互含
    func matchedNearby(for paired: FfiPairedDevice) -> FfiHeadphoneState? {
        let wantMac = paired.address.lowercased().replacingOccurrences(of: "-", with: ":")
        if let byMac = nearbyDevices.first(where: {
            $0.classicMac?.lowercased().replacingOccurrences(of: "-", with: ":") == wantMac
        }) {
            return byMac
        }
        if let binding = bindings.first(where: {
            $0.pairedAddress.lowercased().replacingOccurrences(of: "-", with: ":") == wantMac
        }), let byBind = nearbyDevices.first(where: { $0.id == binding.deviceId }) {
            return byBind
        }
        let pname = paired.name.lowercased()
        return sortedNearbyDevices.first { dev in
            let dname = dev.name.lowercased()
            return dname == pname || pname.contains(dname) || dname.contains(pname)
        }
    }

    /// 反向把附近广播设备关联到系统已配对设备（支持改名耳机绑定后展示真实名字）
    func matchedPaired(for nearby: FfiHeadphoneState) -> FfiPairedDevice? {
        if let mac = nearby.classicMac?.lowercased().replacingOccurrences(of: "-", with: ":") {
            if let byMac = pairedDevices.first(where: {
                $0.address.lowercased().replacingOccurrences(of: "-", with: ":") == mac
            }) {
                return byMac
            }
        }
        if let binding = bindings.first(where: { $0.deviceId == nearby.id }) {
            let bindMac = binding.pairedAddress.lowercased().replacingOccurrences(of: "-", with: ":")
            if let byBind = pairedDevices.first(where: {
                $0.address.lowercased().replacingOccurrences(of: "-", with: ":") == bindMac
            }) {
                return byBind
            }
        }
        let dname = nearby.name.lowercased()
        return sortedPairedDevices.first { paired in
            let pname = paired.name.lowercased()
            return dname == pname || pname.contains(dname) || dname.contains(pname)
        }
    }

    private func handleEngineEvent(_ event: FfiEngineEvent) {
        switch event {
        case .popupTriggered(let device):
            upsertDevice(device)
            popupController.show(device: device, state: self)
            appendLog("触发弹窗事件: \(device.name) RSSI=\(device.rssi.map(String.init) ?? "-")")
        case .deviceUpdated(let device):
            upsertDevice(device)
            popupController.update(device: device, state: self)
        case .popupDismissed(let deviceId, let reason):
            popupController.dismiss(deviceId: deviceId)
            appendLog("弹窗结束: \(deviceId) (\(reason))")
        case .diagnosticPacket:
            break
        }
    }

    private func upsertDevice(_ device: FfiHeadphoneState) {
        if let idx = nearbyDevices.firstIndex(where: { $0.id == device.id }) {
            let old = nearbyDevices[idx]
            nearbyDevices[idx] = device
            if old.battery != device.battery {
                LidPopLogger.log("BLE", "电量更新: \(device.name) left=\(device.battery.left.map(String.init) ?? "-") right=\(device.battery.right.map(String.init) ?? "-") case=\(device.battery.caseBox.map(String.init) ?? "-") single=\(device.battery.single.map(String.init) ?? "-")")
            }
            if old.noiseControl?.mode != device.noiseControl?.mode, let mode = device.noiseControl?.mode {
                appendLog("\(device.name) 降噪状态同步: \(mode)")
            }
        } else {
            nearbyDevices.append(device)
            LidPopLogger.log("BLE", "发现设备: \(device.name) id=\(device.id) rssi=\(device.rssi.map(String.init) ?? "-") mac=\(device.classicMac ?? "-")")
        }
    }

    private func appendLog(_ text: String) {
        LidPopLogger.log("APP", text)
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        logs.insert("[\(fmt.string(from: Date()))] \(text)", at: 0)
        if logs.count > 20 {
            logs.removeLast(logs.count - 20)
        }
    }
}
