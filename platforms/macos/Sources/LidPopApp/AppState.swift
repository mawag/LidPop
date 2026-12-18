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

/// 进行中的降噪模式切换保护窗口，防止硬件生效前到达的旧广播把 UI 弹回旧模式
struct PendingNoiseSwitch {
    let targetMode: FfiAncMode
    let generation: UInt64
    let deadline: Date
}

/// 顶栏运行状态语义（切换语言时据此实时重新格式化）
enum AppStatusState: Equatable {
    case initializing
    case scanning
    case initFailed(String)
    case connecting(String)
    case connectedAndSwitched(String)
    case switchedOutput(String)
    case switchedBuiltInSpeaker
    case switchingNoise(String)
    case noiseSwitchRequested(String, FfiAncMode)
    case noPreviewDevice
    case error(String)

    var text: String {
        switch self {
        case .initializing:
            return L10n.t("status.initializing")
        case .scanning:
            return L10n.t("status.scanning")
        case .initFailed(let detail):
            return L10n.f("status.init_failed", detail)
        case .connecting(let label):
            return L10n.f("status.connecting", label)
        case .connectedAndSwitched(let name):
            return L10n.f("status.connected_switched", name)
        case .switchedOutput(let label):
            return L10n.f("status.switched_output", label)
        case .switchedBuiltInSpeaker:
            return L10n.f("status.switched_output", L10n.t("audio.built_in_speaker"))
        case .switchingNoise(let label):
            return L10n.f("status.switching_noise", label)
        case .noiseSwitchRequested(let label, let mode):
            return L10n.f("status.noise_requested", label, mode.displayTitle)
        case .noPreviewDevice:
            return L10n.t("status.no_preview_device")
        case .error(let msg):
            return msg
        }
    }
}

/// 错误归因时的操作类别，用于拼出结构化本地化错误提示
enum ErrorAction {
    case connect
    case switchOutput
    case switchNoise

    var localizedTitle: String {
        switch self {
        case .connect: return L10n.t("error.action.connect")
        case .switchOutput: return L10n.t("error.action.switch_output")
        case .switchNoise: return L10n.t("error.action.switch_noise")
        }
    }
}

/// 界面日志条目类别（用于准确着色，避免依赖语言关键字匹配）
enum AppLogKind {
    case normal
    case popupTriggered
    case error
}

/// 菜单栏内展示的单条运行日志
struct AppLogEntry: Identifiable {
    let id = UUID()
    let timestamp: String
    let level: LidPopLogLevel
    let kind: AppLogKind
    let message: String

    var formattedLine: String {
        "[\(timestamp)] \(message)"
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var nearbyDevices: [FfiHeadphoneState] = []
    @Published var pairedDevices: [FfiPairedDevice] = []
    @Published var defaultOutputName: String? = nil
    @Published var defaultOutputUID: String = ""
    @Published var defaultInputName: String? = nil
    @Published var isScanning: Bool = false
    /// 系统蓝牙开关与授权状态，菜单栏据此给出引导
    @Published var bluetoothAvailability: BluetoothAvailability = .unknown
    @Published var statusState: AppStatusState = .initializing
    @Published var logs: [AppLogEntry] = []
    @Published var appLanguage: AppLanguage = AppLanguage.current
    @Published var bindings: [FfiDeviceBinding] = []
    @Published var nativeStates: [String: FfiStatePatch] = [:]
    /// 进行中的降噪切换保护窗口（2.5 秒内屏蔽旧广播覆盖，避免滑块来回闪烁）
    @Published var pendingNoiseSwitches: [String: PendingNoiseSwitch] = [:]
    /// 已从设备端确认的最新真实降噪模式
    @Published var confirmedNoiseModes: [String: FfiAncMode] = [:]
    @Published var activePopupError: String? = nil
    @Published var pendingNoiseDevice: String? = nil
    @Published var pendingConnectDevice: String? = nil
    @Published var preferredSettingsTab: Int = 0
    @Published var preselectedNearbyIdForBinding: String? = nil
    @Published var showDeviceManagerSheet: Bool = false
    /// 已忽略的陌生设备指纹集合（不再自动弹窗）
    @Published var ignoredDeviceIds: Set<String> = []
    /// 已忽略设备最近一次展示名称，方便在设置中查看恢复
    @Published var ignoredDeviceNames: [String: String] = [:]
    /// 投屏/独占全屏自动静默防打扰开关
    @Published var quietDuringPresentation: Bool = true
    /// 菜单栏展示风格偏好
    @Published var menuBarDisplayStyle: MenuBarDisplayStyle = .iconAndBattery
    /// 应用内动效开关偏好（默认始终开启）
    @Published var motionPreference: MotionPreference = .alwaysEnabled
    /// 用户为单台设备手动指定的主视觉造型 [设备指纹: 造型 id]，蓝牙信息里没有颜色时靠它区分
    @Published var heroProfileOverrides: [String: String] = [:]
    /// 指定过造型的设备最近一次展示名称，设置页列表用
    @Published var heroProfileOverrideNames: [String: String] = [:]
    /// 当前选中的弹窗皮肤包 id（default / vector / local:<folder>）
    @Published var selectedSkinId: String = HeroSkinManager.defaultSkinId
    /// 可用弹窗皮肤列表（内置默认 / 经典矢量 / 本地自定义）
    @Published var availableSkins: [HeroSkinPack] = []
    /// 皮肤重载版本号，触发已打开的视图及时重新解析贴图
    @Published var skinRevision: Int = 0
    /// 开机自启状态，以系统登录项为准（不写 UserDefaults）
    @Published var launchAtLoginStatus: LoginItem.Status = .disabled

    private static let ignoredIdsKey = "lidpop.ignoredDeviceIds"
    private static let ignoredNamesKey = "lidpop.ignoredDeviceNames"
    private static let quietPresentationKey = "lidpop.quietDuringPresentation"
    private static let heroOverridesKey = "lidpop.heroProfileOverrides"
    private static let heroOverrideNamesKey = "lidpop.heroProfileOverrideNames"

    private let hal = MacPlatformHal()
    private let skinManager = HeroSkinManager()
    private var runtime: LidPopRuntime?
    private let connectionWatcher = BluetoothConnectionWatcher()
    private let bluetoothMonitor = BluetoothAvailabilityMonitor()
    private var isProbingBluetoothAuthorization = false
    private let popupController = PopupWindowController()
    private let settingsController = SettingsWindowController()
    private var errorClearGeneration: UInt64 = 0
    private var noiseSwitchGeneration: UInt64 = 0
    private var lastQuietSyncAt: [String: Date] = [:]
    private var pendingDelayedSyncWork: DispatchWorkItem?
    private var isRefreshingPaired: Bool = false
    private var hasPendingPairedRefresh: Bool = false
    private var pendingAllowDelayedRetry: Bool = false

    var defaultOutput: String {
        defaultOutputName ?? L10n.t("audio.unknown_output")
    }

    var defaultInput: String {
        defaultInputName ?? L10n.t("audio.unknown_input")
    }

    var statusMessage: String {
        // 蓝牙不可用时其他状态都没有意义，优先提示这一条
        bluetoothAvailability.needsAttention ? bluetoothAvailability.title : statusState.text
    }

    /// 顶栏状态点是否亮绿：扫描任务在跑且系统蓝牙可用
    var isScanningHealthy: Bool {
        isScanning && !bluetoothAvailability.needsAttention
    }

    init() {
        // 先同步语言偏好并安装 Rust 日志转发，避免初始化阶段的本地化文案和日志丢失
        L10n.currentLanguage = appLanguage
        LogBridge.install()
        LidPopLogger.announceLevel()
        LidPopLogger.info("APP", "================ LidPop 启动 ================")
        loadUserPreferences()
        refreshAudioNames()
        LidPopLogger.info("APP", "当前默认输出=\(defaultOutputName ?? "-") 默认输入=\(defaultInputName ?? "-") 日志=\(LidPopLogger.logURL.path)")
        setupRuntime()
    }

    private func loadUserPreferences() {
        let defaults = UserDefaults.standard
        if let savedIds = defaults.stringArray(forKey: Self.ignoredIdsKey) {
            ignoredDeviceIds = Set(savedIds)
        }
        if let savedNames = defaults.dictionary(forKey: Self.ignoredNamesKey) as? [String: String] {
            ignoredDeviceNames = savedNames
        }
        if defaults.object(forKey: Self.quietPresentationKey) != nil {
            quietDuringPresentation = defaults.bool(forKey: Self.quietPresentationKey)
        }
        appLanguage = AppLanguage.current
        L10n.currentLanguage = appLanguage
        menuBarDisplayStyle = MenuBarDisplayStyle.current
        motionPreference = MotionPreference.current
        if let saved = defaults.dictionary(forKey: Self.heroOverridesKey) as? [String: String] {
            heroProfileOverrides = saved
        }
        if let saved = defaults.dictionary(forKey: Self.heroOverrideNamesKey) as? [String: String] {
            heroProfileOverrideNames = saved
        }
        availableSkins = skinManager.availableSkins
        selectedSkinId = skinManager.selectedSkinId
        refreshLaunchAtLogin()
    }

    func setAppLanguage(_ language: AppLanguage) {
        AppLanguage.current = language
        L10n.currentLanguage = language
        appLanguage = language
        settingsController.updateLocalizedTitle()
        reloadSkins()
    }

    /// 展示已配对设备名，系统未返回名称时走本地化占位
    func displayPairedName(_ paired: FfiPairedDevice) -> String {
        let trimmed = paired.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L10n.t("common.unnamed_device") : paired.name
    }

    /// 重新读取系统登录项状态（设置页打开时调用，避免用户在系统设置里改过后显示过期）
    func refreshLaunchAtLogin() {
        launchAtLoginStatus = LoginItem.status
    }

    /// 开关开机自启。失败时返回错误描述，并把状态拉回系统的真实值。
    func setLaunchAtLogin(_ enabled: Bool) -> String? {
        defer { refreshLaunchAtLogin() }
        do {
            try LoginItem.setEnabled(enabled)
            LidPopLogger.info("APP", "开机自启已\(enabled ? "开启" : "关闭")，系统状态=\(LoginItem.status)")
            return nil
        } catch {
            LidPopLogger.error("APP", "开机自启\(enabled ? "开启" : "关闭")失败：\(error.localizedDescription)")
            return error.localizedDescription
        }
    }

    func setQuietDuringPresentation(_ enabled: Bool) {
        quietDuringPresentation = enabled
        UserDefaults.standard.set(enabled, forKey: Self.quietPresentationKey)
    }

    func setMenuBarDisplayStyle(_ style: MenuBarDisplayStyle) {
        menuBarDisplayStyle = style
        MenuBarDisplayStyle.current = style
    }

    func setMotionPreference(_ pref: MotionPreference) {
        motionPreference = pref
        MotionPreference.current = pref
    }

    /// 弹窗主视觉该用哪套造型（用户手动指定优先）
    func heroProfile(for device: FfiHeadphoneState) -> HeadphoneVisualProfile {
        HeadphoneVisualCatalog.resolve(device: device, overrideId: heroProfileOverrides[device.id])
    }

    /// 结合当前皮肤包解析最终主视觉场景（本地皮肤 → 内置矢量）
    func heroScene(for device: FfiHeadphoneState) -> HeroScene {
        _ = skinRevision
        let profile = heroProfile(for: device)
        return skinManager.resolveScene(for: profile, skinId: selectedSkinId)
    }

    var selectedSkinPack: HeroSkinPack? {
        availableSkins.first { $0.id == selectedSkinId }
    }

    func setSelectedSkin(_ skinId: String) {
        skinManager.setSelectedSkin(skinId)
        selectedSkinId = skinManager.selectedSkinId
        skinRevision &+= 1
    }

    func reloadSkins() {
        skinManager.reload()
        availableSkins = skinManager.availableSkins
        selectedSkinId = skinManager.selectedSkinId
        skinRevision &+= 1
    }

    func openSkinsDirectory() {
        skinManager.openUserSkinsDirectory()
    }

    /// 手动指定某台设备的造型；传 nil 恢复自动识别
    func setHeroProfileOverride(deviceId: String, name: String, profileId: String?) {
        if let profileId {
            heroProfileOverrides[deviceId] = profileId
            heroProfileOverrideNames[deviceId] = name
        } else {
            heroProfileOverrides.removeValue(forKey: deviceId)
            heroProfileOverrideNames.removeValue(forKey: deviceId)
        }
        UserDefaults.standard.set(heroProfileOverrides, forKey: Self.heroOverridesKey)
        UserDefaults.standard.set(heroProfileOverrideNames, forKey: Self.heroOverrideNamesKey)
    }

    func ignoreDevice(id: String, name: String) {
        ignoredDeviceIds.insert(id)
        ignoredDeviceNames[id] = name
        UserDefaults.standard.set(Array(ignoredDeviceIds), forKey: Self.ignoredIdsKey)
        UserDefaults.standard.set(ignoredDeviceNames, forKey: Self.ignoredNamesKey)
        popupController.dismiss(deviceId: id)
        runtime?.dismissPopup(deviceId: id, reason: .userClosed)
        appendLog(L10n.f("log.device_ignored", name))
    }

    func unignoreDevice(id: String) {
        let name = ignoredDeviceNames[id] ?? id
        ignoredDeviceIds.remove(id)
        ignoredDeviceNames.removeValue(forKey: id)
        UserDefaults.standard.set(Array(ignoredDeviceIds), forKey: Self.ignoredIdsKey)
        UserDefaults.standard.set(ignoredDeviceNames, forKey: Self.ignoredNamesKey)
        appendLog(L10n.f("log.device_unignored", name))
    }

    private func setupRuntime() {
        bluetoothMonitor.start { [weak self] availability in
            DispatchQueue.main.async {
                self?.handleBluetoothAvailability(availability)
            }
        }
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
            LidPopLogger.info("APP", "本机蓝牙地址(系统)=\(hal.classic.localHostAddress() ?? "-") 配置里的本机地址=\(cfg.localHostMac ?? "-")")
            if cfg.localHostMac == nil, let hostMac = hal.classic.localHostAddress() {
                cfg.localHostMac = hostMac
                do {
                    try rt.updateConfig(config: cfg)
                    appendLog(L10n.f("log.host_mac_saved", hostMac))
                } catch {
                    appendLog(level: .error, L10n.f("log.host_mac_save_failed", error.localizedDescription))
                }
            }

            refreshPaired()
            refreshBindings()
            connectionWatcher.start { [weak self] in
                DispatchQueue.main.async {
                    self?.refreshPaired()
                }
            }
            hal.appleControl.startListeningModeMonitor { [weak self] address, mode in
                DispatchQueue.main.async {
                    self?.handleNativeListeningModeChanged(address: address, mode: mode)
                }
            }
        } catch {
            statusState = .initFailed(error.localizedDescription)
            appendLog(level: .error, L10n.f("log.runtime_error", error.localizedDescription))
        }
        startScanning()
    }

    /// 启动 BLE 扫描；失败时保留错误状态，等蓝牙恢复可用后再重试
    private func startScanning() {
        guard let rt = runtime, !isScanning else { return }
        do {
            try rt.start()
            isScanning = true
            statusState = .scanning
            appendLog(L10n.t("log.ble_started"))
        } catch {
            statusState = .initFailed(error.localizedDescription)
            appendLog(level: .error, L10n.f("log.runtime_error", error.localizedDescription))
        }
    }

    private func handleBluetoothAvailability(_ availability: BluetoothAvailability) {
        let previous = bluetoothAvailability
        guard availability != previous else { return }
        bluetoothAvailability = availability
        LidPopLogger.info("APP", "系统蓝牙状态 \(previous) -> \(availability)")

        if availability.needsAttention {
            appendLog(level: .error, availability.title)
        } else if availability == .ready {
            if previous.needsAttention {
                appendLog(L10n.t("log.bluetooth_restored"))
            }
            // 比如启动时没授权导致扫描没起来，授权后在这里补一次；已在扫描时直接跳过
            startScanning()
        }
    }

    /// 点开菜单栏面板时调用：未授权状态下用探针子进程看一眼系统里是不是已经改成允许了。
    /// 本进程的授权值是启动时缓存的，已允许也只能重启生效，所以这里只负责把提示切成「立即重启」。
    func recheckBluetoothAuthorization() {
        guard bluetoothAvailability == .unauthorized, !isProbingBluetoothAuthorization else { return }
        isProbingBluetoothAuthorization = true
        BluetoothAvailabilityMonitor.probeAuthorizationInFreshProcess { [weak self] authorization in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isProbingBluetoothAuthorization = false
                LidPopLogger.debug("APP", "蓝牙授权探针结果=\(authorization.map { String($0.rawValue) } ?? "失败")")
                guard authorization == .allowedAlways, self.bluetoothAvailability == .unauthorized else { return }
                self.handleBluetoothAvailability(.relaunchRequired)
            }
        }
    }

    /// 重启 LidPop：交给 LaunchServices 另起一个新实例，起来后再退出当前进程。
    /// 不用「子进程等退出再 open」：App 退出时系统会把它拉起的子进程一并清掉，脚本根本等不到 open（2026-12-17 实测）。
    func relaunchApp() {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else {
            // swift run 之类的裸二进制没法自动拉起，只能提示手动重开
            LidPopLogger.error("APP", "当前不是从 .app 启动，无法自动重启：\(bundleURL.path)")
            appendLog(level: .error, L10n.t("log.relaunch_unavailable"))
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        // 默认会直接激活正在运行的自己，必须显式要求新实例
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        LidPopLogger.info("APP", "准备重启 LidPop：\(bundleURL.path)")
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { [weak self] _, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    LidPopLogger.error("APP", "拉起新实例失败：\(error.localizedDescription)")
                    self.appendLog(level: .error, L10n.t("log.relaunch_unavailable"))
                    return
                }
                self.stopAndQuit()
            }
        }
    }

    /// 菜单栏引导按钮：跳到对应的系统设置页
    func openBluetoothSettings() {
        if !BluetoothAvailabilityMonitor.openSettings(for: bluetoothAvailability) {
            LidPopLogger.error("APP", "打开蓝牙系统设置失败，状态=\(bluetoothAvailability)")
        }
    }

    func refreshAudioNames() {
        defaultOutputName = hal.coreAudio.defaultOutputDeviceName()
        defaultOutputUID = hal.coreAudio.defaultOutputDeviceUID() ?? ""
        defaultInputName = hal.coreAudio.defaultInputDeviceName()
    }

    /// 精确判断指定设备当前是否为系统默认音频输出（优先匹配蓝牙 MAC UID，其次匹配名称）
    func isDefaultOutput(mac: String?, names: [String]) -> Bool {
        if let mac, !mac.isEmpty {
            let macDash = mac.uppercased().replacingOccurrences(of: ":", with: "-")
            if !defaultOutputUID.isEmpty && defaultOutputUID.uppercased().contains(macDash) {
                return true
            }
        }
        guard let rawOut = defaultOutputName else { return false }
        let currentOut = rawOut.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !currentOut.isEmpty else { return false }
        return names.contains { name in
            let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return !n.isEmpty && currentOut.caseInsensitiveCompare(n) == .orderedSame
        }
    }

    /// 菜单栏外露最低电量徽章（优先当前默认输出/已连接耳机）
    var menuBarBatteryBadge: (percent: Int, isLow: Bool, isOverEar: Bool)? {
        let connected = sortedPairedDevices.filter(\.connected)
        guard !connected.isEmpty else { return nil }
        let preferred = connected.first { p in
            let adv = matchedNearby(for: p)
            return isDefaultOutput(mac: p.address, names: [p.name, adv?.name ?? ""])
        } ?? connected.first
        guard let target = preferred else { return nil }
        let adv = matchedNearby(for: target)
        guard let bat = displayBattery(for: target, adv: adv) else { return nil }
        let isOverEar = (adv?.capabilities.formFactor == .overEarSingle) || (bat.single != nil && bat.left == nil && bat.right == nil)
        let minVal: UInt8?
        if let s = bat.single {
            minVal = s
        } else {
            let buds = [bat.left, bat.right].compactMap { $0 }
            minVal = buds.min() ?? bat.caseBox
        }
        guard let pct = minVal else { return nil }
        return (Int(pct), pct <= 20, isOverEar)
    }

    func refreshPaired(allowDelayedRetry: Bool = true) {
        guard let rt = self.runtime else { return }
        if isRefreshingPaired {
            hasPendingPairedRefresh = true
            pendingAllowDelayedRetry = pendingAllowDelayedRetry || allowDelayedRetry
            return
        }
        isRefreshingPaired = true
        let existingQuietSync = self.lastQuietSyncAt
        let appleControl = self.hal.appleControl
        let now = Date()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            appleControl.resyncListeningModeMonitor()
            let list: [FfiPairedDevice]
            do {
                list = try rt.listPairedDevices()
            } catch {
                LidPopLogger.error("APP", "读取已配对设备失败: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self?.finishPairedRefreshAndDrainPending()
                }
                return
            }
            var patches: [String: FfiStatePatch] = [:]
            var syncedKeys: [String] = []

            for dev in list where dev.connected {
                let norm = Self.normMac(dev.address)
                if dev.vendorId == 0x004C {
                    if let patch = rt.refreshNativeState(deviceIdOrAddress: dev.address) {
                        patches[norm] = patch
                    }
                } else {
                    // 非 Apple 经典蓝牙设备（如小米 RFCOMM）：按 8 秒节流静默确保控制会话已建链（已建链在 Rust 侧直接短路）
                    let lastTry = existingQuietSync[norm]
                    let canSync = lastTry == nil || now.timeIntervalSince(lastTry!) >= 8.0
                    if canSync {
                        syncedKeys.append(norm)
                        _ = rt.refreshNativeState(deviceIdOrAddress: dev.address)
                    }
                }
            }

            DispatchQueue.main.async {
                guard let self else { return }
                defer { self.finishPairedRefreshAndDrainPending() }
                self.pairedDevices = list
                // 清理已断开或已移除设备的本地缓存，防止关机后残留佩戴/电量/降噪旧状态
                let connectedMacs = Set(list.filter(\.connected).map { Self.normMac($0.address) })
                let disconnectedMacs = Set(list.filter { !$0.connected }.map { Self.normMac($0.address) })
                for key in Array(self.nativeStates.keys) where !connectedMacs.contains(key) {
                    self.nativeStates.removeValue(forKey: key)
                }
                for key in Array(self.lastQuietSyncAt.keys) where !connectedMacs.contains(key) {
                    self.lastQuietSyncAt.removeValue(forKey: key)
                }
                for key in disconnectedMacs {
                    self.confirmedNoiseModes.removeValue(forKey: key)
                }
                for k in syncedKeys {
                    self.lastQuietSyncAt[k] = Date()
                }
                for (k, v) in patches {
                    self.nativeStates[k] = v
                    if let mode = v.noiseControl?.mode {
                        let isPending = self.pendingNoiseSwitches[k].map { Date() < $0.deadline } ?? false
                        if !isPending {
                            self.confirmedNoiseModes[k] = mode
                        }
                    }
                }
                self.refreshAudioNames()

                // 若刚连上的 Apple 设备尚未注册完 CoreAudio 'lstm'，1.2 秒后补查一次
                if allowDelayedRetry {
                    let missingAppleMode = list.contains { dev in
                        guard dev.connected, dev.vendorId == 0x004C else { return false }
                        let norm = Self.normMac(dev.address)
                        return self.nativeStates[norm]?.noiseControl == nil && self.confirmedNoiseModes[norm] == nil
                    }
                    if missingAppleMode {
                        self.scheduleDelayedPairedRefresh(delay: 1.2)
                    }
                }
            }
        }
    }

    private func finishPairedRefreshAndDrainPending() {
        isRefreshingPaired = false
        guard hasPendingPairedRefresh else { return }
        let retry = pendingAllowDelayedRetry
        hasPendingPairedRefresh = false
        pendingAllowDelayedRetry = false
        refreshPaired(allowDelayedRetry: retry)
    }

    private func scheduleDelayedPairedRefresh(delay: TimeInterval) {
        pendingDelayedSyncWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.refreshPaired(allowDelayedRetry: false)
        }
        pendingDelayedSyncWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    nonisolated static func normMac(_ addr: String) -> String {
        addr.lowercased().replacingOccurrences(of: "-", with: ":")
    }

    func connectAndSwitchOutput(target: String, label: String) {
        guard let rt = self.runtime else { return }
        clearPopupError()
        pendingConnectDevice = target
        statusState = .connecting(label)
        let inputBefore = hal.coreAudio.defaultInputDeviceName() ?? L10n.t("audio.unknown_input")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let name = try rt.connect(deviceIdOrAddress: target)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingConnectDevice = nil
                    self.clearPopupError()
                    self.refreshAudioNames()
                    let inputAfter = self.defaultInput
                    self.statusState = .connectedAndSwitched(name)
                    self.appendLog(L10n.f("log.connected_switched", name, inputBefore, inputAfter))
                    self.refreshPaired()
                    // 经典蓝牙建链后 CoreAudio 'lstm' 或 RFCOMM 就绪可能有 1~1.5s 延迟，补查一次当前降噪状态
                    self.scheduleDelayedPairedRefresh(delay: 1.2)
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingConnectDevice = nil
                    let friendly = self.friendlyErrorMessage(error, action: .connect)
                    self.statusState = .error(friendly)
                    self.showPopupError(friendly)
                    self.appendLog(level: .error, L10n.f("log.connect_failed", label, error.localizedDescription))
                }
            }
        }
    }

    func switchAudioOutput(hint: String, isBuiltInSpeaker: Bool = false) {
        guard let rt = self.runtime else { return }
        clearPopupError()
        let inputBefore = hal.coreAudio.defaultInputDeviceName() ?? L10n.t("audio.unknown_input")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try rt.setAudioOutput(deviceHint: hint)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.clearPopupError()
                    self.refreshAudioNames()
                    let inputAfter = self.defaultInput
                    self.statusState = isBuiltInSpeaker ? .switchedBuiltInSpeaker : .switchedOutput(hint)
                    self.appendLog(L10n.f("log.switched_output", self.defaultOutput, inputBefore, inputAfter))
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    let friendly = self.friendlyErrorMessage(error, action: .switchOutput)
                    self.statusState = .error(friendly)
                    self.showPopupError(friendly)
                    let displayHint = isBuiltInSpeaker ? L10n.t("audio.built_in_speaker") : hint
                    self.appendLog(level: .error, L10n.f("log.switch_output_failed", displayHint, error.localizedDescription))
                }
            }
        }
    }

    func setNoiseMode(target: String, label: String, mode: FfiAncMode, deviceId: String? = nil) {
        guard let rt = self.runtime else { return }
        clearPopupError()

        noiseSwitchGeneration &+= 1
        let gen = noiseSwitchGeneration
        let keys = noiseKeysFor(target: target, deviceId: deviceId)
        let pending = PendingNoiseSwitch(
            targetMode: mode,
            generation: gen,
            deadline: Date().addingTimeInterval(2.5)
        )
        for k in keys {
            pendingNoiseSwitches[k] = pending
        }

        // 2.5 秒保护窗口兜底释放：若硬件未推送新状态，超时后对齐真实状态
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.clearPendingNoiseSwitch(keys: keys, generation: gen)
        }

        pendingNoiseDevice = target
        statusState = .switchingNoise(label)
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
                        if let actualMode = refreshed.noiseControl?.mode {
                            for k in keys {
                                self.confirmedNoiseModes[k] = actualMode
                            }
                            if actualMode == mode {
                                // 硬件已确认生效，立即解除保护锁（无缝保持在目标态）
                                self.clearPendingNoiseSwitch(keys: keys, generation: gen)
                            }
                        }
                    }
                    self.statusState = .noiseSwitchRequested(label, mode)
                    self.appendLog(L10n.f("log.noise_requested", label, mode.displayTitle))

                    // 对不主动推送降噪状态的设备，700ms 后补查一次原生状态
                    let rtRef = rt
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.7) { [weak self] in
                        let latePatch = rtRef.refreshNativeState(deviceIdOrAddress: target)
                        DispatchQueue.main.async {
                            guard let self, let latePatch else { return }
                            self.nativeStates[Self.normMac(target)] = latePatch
                            if let actual = latePatch.noiseControl?.mode {
                                for k in keys {
                                    self.confirmedNoiseModes[k] = actual
                                }
                                if actual == mode {
                                    self.clearPendingNoiseSwitch(keys: keys, generation: gen)
                                }
                            }
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingNoiseDevice = nil
                    self.clearPendingNoiseSwitch(keys: keys, generation: gen)
                    let friendly = self.friendlyErrorMessage(error, action: .switchNoise)
                    self.statusState = .error(friendly)
                    self.showPopupError(friendly)
                    self.appendLog(level: .error, L10n.f("log.noise_failed", label, error.localizedDescription))
                }
            }
        }
    }

    private func noiseKeysFor(target: String, deviceId: String?) -> [String] {
        var result = Set<String>()
        result.insert(Self.normMac(target))
        result.insert(target)
        if let deviceId {
            result.insert(deviceId)
            if let nearby = nearbyDevices.first(where: { $0.id == deviceId }),
               let mac = nearby.classicMac {
                result.insert(Self.normMac(mac))
            }
        }
        if let paired = pairedDevices.first(where: { Self.normMac($0.address) == Self.normMac(target) }) {
            result.insert(Self.normMac(paired.address))
            if let adv = matchedNearby(for: paired) {
                result.insert(adv.id)
            }
        }
        return Array(result)
    }

    private func clearPendingNoiseSwitch(keys: [String], generation: UInt64) {
        for k in keys {
            if pendingNoiseSwitches[k]?.generation == generation {
                pendingNoiseSwitches.removeValue(forKey: k)
            }
        }
    }

    /// 读取设备当前生效的降噪模式（保护期内优先锁定目标模式，屏蔽旧广播覆写防止闪烁）
    func effectiveNoiseMode(deviceId: String?, mac: String?, adv: FfiHeadphoneState?, native: FfiStatePatch?) -> FfiAncMode? {
        let now = Date()
        if let mac {
            let norm = Self.normMac(mac)
            if let pending = pendingNoiseSwitches[norm], now < pending.deadline {
                return pending.targetMode
            }
        }
        if let deviceId, let pending = pendingNoiseSwitches[deviceId], now < pending.deadline {
            return pending.targetMode
        }
        if let nativeMode = native?.noiseControl?.mode {
            return nativeMode
        }
        if let advMode = adv?.noiseControl?.mode {
            return advMode
        }
        if let mac, let confirmed = confirmedNoiseModes[Self.normMac(mac)] {
            return confirmed
        }
        if let deviceId, let confirmed = confirmedNoiseModes[deviceId] {
            return confirmed
        }
        return nil
    }

    func openSettingsForBinding(nearbyDeviceId: String) {
        preferredSettingsTab = 1
        preselectedNearbyIdForBinding = nearbyDeviceId
        showDeviceManagerSheet = true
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

    private func friendlyErrorMessage(_ error: Error, action: ErrorAction) -> String {
        let actionTitle = action.localizedTitle
        if let ffiError = error as? FfiError {
            switch ffiError {
            case .AmbiguousDevice, .DeviceNotPaired, .DeviceNotFound:
                return L10n.f("error.need_binding", actionTitle)
            case .DeviceDisconnected:
                return L10n.f("error.device_disconnected", actionTitle)
            case .AudioEndpointNotFound:
                return L10n.f("error.audio_endpoint_not_found", actionTitle)
            case .ChannelTimeoutBusy(let isL2cap):
                return isL2cap
                    ? L10n.t("error.channel_timeout_l2cap")
                    : L10n.t("error.channel_timeout_rfcomm_busy")
            case .NativeControlUnavailable(let reason):
                if reason.hasPrefix("lstm_missing") {
                    return L10n.t("error.native_lstm_missing")
                }
                if reason.hasPrefix("lstm_readonly") {
                    return L10n.t("error.native_lstm_readonly")
                }
                return L10n.t("error.native_lstm_unchanged")
            case .InvalidMacAddress:
                return L10n.t("error.invalid_mac")
            case .ChannelOpenFailed(let msg), .Unsupported(let msg), .Platform(let msg), .Runtime(let msg), .Config(let msg):
                return L10n.f("error.generic_failed", actionTitle, msg)
            }
        }
        return L10n.f("error.generic_failed", actionTitle, error.localizedDescription)
    }

    func stopAndQuit() {
        hal.appleControl.stopListeningModeMonitor()
        connectionWatcher.stop()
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

    /// 判断已配对设备是否为耳机类设备，避免把手机或手表当成耳机预览
    func isLikelyHeadphone(_ paired: FfiPairedDevice) -> Bool {
        let norm = Self.normMac(paired.address)
        if nativeStates[norm] != nil {
            return true
        }
        if paired.vendorId == 0x004C, let pid = paired.productId, (pid >> 8) == 0x20 {
            return true
        }
        let low = paired.name.lowercased()
        let keywords = [
            "airpods", "beats", "buds", "pods", "headphone", "earbud",
            "studio pro", "studio3", "solo", "xm4", "xm5", "bose", "quietcomfort", "耳机" // i18n-ignore
        ]
        return keywords.contains { low.contains($0) }
    }

    /// 当已配对耳机暂时没有收到 BLE 广播时，结合系统配对信息与原生控制状态拼出预览数据
    func previewState(for paired: FfiPairedDevice) -> FfiHeadphoneState {
        if let adv = matchedNearby(for: paired) {
            return adv
        }
        let norm = Self.normMac(paired.address)
        let native = nativeStates[norm]
        let boundId = bindings.first(where: { Self.normMac($0.pairedAddress) == norm })?.deviceId
        let low = paired.name.lowercased()

        let brand: String
        if paired.vendorId == 0x004C || low.contains("airpods") || low.contains("beats") {
            brand = "apple"
        } else if low.contains("xiaomi") || low.contains("redmi") {
            brand = "xiaomi"
        } else {
            brand = "unknown"
        }

        // Apple 经典蓝牙 productId（如 0x2017）与 BLE 广播型号（0x1720）高低字节互换
        let modelId: String?
        if paired.vendorId == 0x004C, let pid = paired.productId, (pid >> 8) == 0x20 {
            modelId = String(format: "0x%04X", pid.byteSwapped)
        } else {
            modelId = nil
        }

        let overEarPids: Set<UInt16> = [0x200A, 0x2017, 0x2009, 0x200C, 0x201F]
        let isOverEar = (paired.vendorId == 0x004C && paired.productId.map { overEarPids.contains($0) } == true)
            || (native?.battery?.single != nil && native?.battery?.left == nil && native?.battery?.right == nil)
            || low.contains("airpods max")
            || low.contains("beats studio")
            || low.contains("beats solo")
            || low.contains("studio pro")
            || low.contains("headphone")

        let currentMode = effectiveNoiseMode(
            deviceId: boundId,
            mac: paired.address,
            adv: nil,
            native: native
        )

        let supportsNoiseControl = currentMode != nil
            || low.contains("beats studio")
            || low.contains("airpods pro")
            || low.contains("airpods max")
            || low.contains("redmi")
            || low.contains("xiaomi")
            || low.contains("buds")

        let noiseCap: FfiNoiseControlCapability?
        if supportsNoiseControl {
            var modes: [FfiModeCapability] = [
                FfiModeCapability(mode: .off, level: nil, subToggles: []),
                FfiModeCapability(mode: .noiseCancellation, level: nil, subToggles: []),
                FfiModeCapability(mode: .transparency, level: nil, subToggles: []),
            ]
            if currentMode == .adaptive {
                modes.append(FfiModeCapability(mode: .adaptive, level: nil, subToggles: []))
            }
            noiseCap = FfiNoiseControlCapability(modes: modes)
        } else {
            noiseCap = nil
        }

        let battery = native?.battery ?? FfiBatteryInfo(
            left: nil,
            right: nil,
            caseBox: nil,
            single: nil,
            chargingLeft: false,
            chargingRight: false,
            chargingCase: false,
            chargingSingle: false
        )

        let controlTransport: FfiTransportKind
        if brand == "apple" {
            controlTransport = .l2cap(psm: 0x1001)
        } else if brand == "xiaomi" {
            controlTransport = .rfcomm(serviceUuid: "0000fd2d-0000-1000-8000-00805f9b34fb", fallbackChannel: 24)
        } else {
            controlTransport = .none
        }

        return FfiHeadphoneState(
            id: boundId ?? "paired:\(norm)",
            name: paired.name,
            brand: brand,
            modelId: modelId,
            connection: paired.connected ? .connected : .nearbyAdvertised,
            rssi: nil,
            lidOpen: true,
            battery: battery,
            wear: paired.connected ? native?.wear : nil,
            noiseControl: currentMode.map { FfiNoiseControlState(mode: $0, level: nil, activeToggles: []) },
            toggles: [],
            capabilities: FfiDeviceCapabilities(
                formFactor: isOverEar ? .overEarSingle : .twsWithCase,
                hasLidEvent: !isOverEar,
                hasWearDetection: native?.wear != nil,
                noiseControl: noiseCap,
                toggles: [],
                controlTransport: controlTransport
            ),
            animationPath: nil,
            lastSeenMs: 0,
            classicMac: paired.address,
            connectedHostTail: nil
        )
    }

    /// 当前是否存在可供手动打开弹窗的真实耳机设备
    var canPreviewPopup: Bool {
        defaultPreviewCandidate() != nil
    }

    private func defaultPreviewCandidate() -> FfiHeadphoneState? {
        if let pairedAdv = sortedPairedDevices.compactMap({ matchedNearby(for: $0) }).first {
            return pairedAdv
        }
        if let connectedPaired = sortedPairedDevices.first(where: { $0.connected && isLikelyHeadphone($0) }) {
            return previewState(for: connectedPaired)
        }
        if let nearby = sortedNearbyDevices.first {
            return nearby
        }
        if let anyPaired = sortedPairedDevices.first(where: { isLikelyHeadphone($0) }) {
            return previewState(for: anyPaired)
        }
        return nil
    }

    func previewPopup(for specifiedDevice: FfiHeadphoneState? = nil) {
        guard let candidate = specifiedDevice ?? defaultPreviewCandidate() else {
            statusState = .noPreviewDevice
            appendLog(L10n.t("log.preview_skipped"))
            return
        }
        let dismissSecs = Int(runtime?.getConfig().proximity.popupAutoDismissSecs ?? 6)
        popupController.show(device: candidate, state: self, autoDismissSecs: dismissSecs)
    }

    func switchToBuiltInSpeaker() {
        switchAudioOutput(hint: CoreAudioBridge.builtInSpeakerHint, isBuiltInSpeaker: true)
    }

    func loadConfig() -> FfiAppConfig? {
        runtime?.getConfig()
    }

    func saveConfig(_ cfg: FfiAppConfig) -> Bool {
        guard let rt = runtime else { return false }
        do {
            try rt.updateConfig(config: cfg)
            appendLog(L10n.f("log.config_updated", Int(cfg.proximity.fastTriggerRssiDbm), Int(cfg.proximity.normalTriggerRssiDbm)))
            return true
        } catch {
            appendLog(level: .error, L10n.f("log.config_save_failed", error.localizedDescription))
            return false
        }
    }

    func refreshBindings() {
        bindings = runtime?.listBindings() ?? []
    }

    func bindDevice(deviceId: String, pairedAddress: String, pairedName: String) {
        try? runtime?.bindDevice(deviceId: deviceId, pairedAddress: pairedAddress, pairedName: pairedName)
        refreshBindings()
        appendLog(L10n.f("log.device_bound", deviceId, pairedName))
    }

    func unbindDevice(deviceId: String) {
        try? runtime?.unbindDevice(deviceId: deviceId)
        refreshBindings()
        appendLog(L10n.f("log.device_unbound", deviceId))
    }

    /// 已连接且为当前默认输出排最前 -> 其他已连接 -> 附近有实时广播的耳机 -> 按名字排序
    /// 注意：此处不可调用 `matchedPaired` 避免循环递归
    var sortedPairedDevices: [FfiPairedDevice] {
        pairedDevices.sorted { a, b in
            let aOut = a.connected && isDefaultOutput(mac: a.address, names: [a.name])
            let bOut = b.connected && isDefaultOutput(mac: b.address, names: [b.name])
            if aOut != bOut {
                return aOut && !bOut
            }
            if a.connected != b.connected {
                return a.connected && !b.connected
            }
            let aNearby = hasNearbyMatch(for: a)
            let bNearby = hasNearbyMatch(for: b)
            if aNearby != bNearby {
                return aNearby && !bNearby
            }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    private func hasNearbyMatch(for paired: FfiPairedDevice) -> Bool {
        let wantMac = Self.normMac(paired.address)
        if nearbyDevices.contains(where: { $0.classicMac.map(Self.normMac) == wantMac }) {
            return true
        }
        if let binding = bindings.first(where: { Self.normMac($0.pairedAddress) == wantMac }),
           nearbyDevices.contains(where: { $0.id == binding.deviceId }) {
            return true
        }
        let pname = paired.name.lowercased()
        return nearbyDevices.contains { dev in
            Self.nameLikelyMatches(paired: paired, pairedLowerName: pname, nearby: dev)
        }
    }

    /// 已配对设备与附近广播按名字兜底匹配：名称相等或互相包含，且 Apple 型号不冲突。
    /// 只靠名字互含时配对名「AirPods」会命中附近所有「AirPods Pro / Pro 2 / 3」，
    /// 按 RSSI 挑最强的那台就会在几台之间来回换，电量和降噪模块跟着闪。
    nonisolated static func nameLikelyMatches(
        paired: FfiPairedDevice,
        pairedLowerName pname: String,
        nearby dev: FfiHeadphoneState
    ) -> Bool {
        if appleModelMismatch(paired: paired, nearby: dev) {
            return false
        }
        let dname = dev.name.lowercased()
        return dname == pname || pname.contains(dname) || dname.contains(pname)
    }

    /// Apple 经典蓝牙 productId（如 AirPods 2 的 0x200F）与 BLE 广播型号（0x0F20）高低字节互换，
    /// 两边都有型号且对不上时判为不是同一台；任一侧缺型号时不做判断（与 Rust 侧 apple_model_mismatch 一致）
    nonisolated static func appleModelMismatch(paired: FfiPairedDevice, nearby dev: FfiHeadphoneState) -> Bool {
        guard dev.brand == "apple",
              paired.vendorId == 0x004C,
              let pid = paired.productId, (pid >> 8) == 0x20,
              let raw = dev.modelId else {
            return false
        }
        let hex = raw.hasPrefix("0x") || raw.hasPrefix("0X") ? String(raw.dropFirst(2)) : raw
        guard let model = UInt16(hex, radix: 16) else { return false }
        return model != pid.byteSwapped
    }

    /// 设备卡片和菜单栏徽章展示的电量。
    /// 已连接的 Apple 耳机优先用系统原生电量：Apple 广播里没有 MAC，附近同型号耳机一多，
    /// 按名字对上的那台未必是自己的；原生电量直接来自这台设备，精度也是 1%（广播只有 10% 一档）
    func displayBattery(for paired: FfiPairedDevice, adv: FfiHeadphoneState?) -> FfiBatteryInfo? {
        let native = nativeStates[Self.normMac(paired.address)]?.battery
        if paired.connected, paired.vendorId == 0x004C, let native {
            return native
        }
        return adv?.battery ?? native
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
            Self.nameLikelyMatches(paired: paired, pairedLowerName: pname, nearby: dev)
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
        return sortedPairedDevices.first { paired in
            Self.nameLikelyMatches(paired: paired, pairedLowerName: paired.name.lowercased(), nearby: nearby)
        }
    }

    private func handleEngineEvent(_ event: FfiEngineEvent) {
        switch event {
        case .popupTriggered(let device):
            upsertDevice(device)
            if ignoredDeviceIds.contains(device.id) {
                runtime?.dismissPopup(deviceId: device.id, reason: .userClosed)
                appendLog(L10n.f("log.ignored_popup_skipped", device.name))
                return
            }
            if quietDuringPresentation && PresentationGuard.isScreenCaptured() {
                runtime?.dismissPopup(deviceId: device.id, reason: .userClosed)
                appendLog(L10n.f("log.presentation_quiet", device.name))
                return
            }
            let dismissSecs = Int(runtime?.getConfig().proximity.popupAutoDismissSecs ?? 6)
            LidPopLogger.debug("APP", "弹窗触发详情 id=\(device.id) conn=\(device.connection) rssi=\(device.rssi.map(String.init) ?? "-") lidOpen=\(device.lidOpen.map(String.init) ?? "-") battery=\(device.battery) anc=\(device.noiseControl.map { "\($0.mode)" } ?? "-") 自动收起=\(dismissSecs)s")
            popupController.show(device: device, state: self, autoDismissSecs: dismissSecs)
            appendLog(kind: .popupTriggered, L10n.f("log.popup_triggered", device.name, device.rssi.map { "\($0) dBm" } ?? "-"))

            // 已连接设备弹窗若尚未拿到当前降噪模式，静默补拉一次
            if device.connection == .connected,
               let target = matchedPaired(for: device)?.address ?? device.classicMac,
               effectiveNoiseMode(deviceId: device.id, mac: target, adv: device, native: nativeStates[Self.normMac(target)]) == nil,
               let rt = self.runtime {
                let norm = Self.normMac(target)
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    if let patch = rt.refreshNativeState(deviceIdOrAddress: target) {
                        DispatchQueue.main.async {
                            self?.nativeStates[norm] = patch
                            if let mode = patch.noiseControl?.mode {
                                self?.confirmedNoiseModes[norm] = mode
                            }
                        }
                    }
                }
            }
        case .deviceUpdated(let device):
            upsertDevice(device)
            if let actualMode = device.noiseControl?.mode {
                let keys = noiseKeysFor(target: device.classicMac ?? device.id, deviceId: device.id)
                for k in keys {
                    confirmedNoiseModes[k] = actualMode
                }
                // 如果存在保护期内的切换请求：只有当硬件回包匹配目标模式时才解除保护；旧包一律忽略不弹回
                let now = Date()
                for k in keys {
                    if let pending = pendingNoiseSwitches[k], now < pending.deadline {
                        if actualMode == pending.targetMode {
                            clearPendingNoiseSwitch(keys: keys, generation: pending.generation)
                        }
                    }
                }
            }
            popupController.update(device: device, state: self)
        case .popupDismissed(let deviceId, let reason):
            // 鼠标正在悬停或悬停后剩余倒计时未走完时，忽略 Rust 引擎侧的自动超时关闭
            if reason == .timeout && popupController.shouldDeferTimeoutDismiss(for: deviceId) {
                LidPopLogger.debug("APP", "忽略引擎超时关闭（悬停中或本地倒计时未走完）: \(deviceId)")
                return
            }
            popupController.dismiss(deviceId: deviceId)
            appendLog(L10n.f("log.popup_dismissed", deviceId, "\(reason)"))
        case .deviceLost(let deviceId):
            nearbyDevices.removeAll { $0.id == deviceId }
            confirmedNoiseModes.removeValue(forKey: deviceId)
            LidPopLogger.debug("BLE", "设备离场，已清理缓存: \(deviceId)")
        case .controlStateChanged(let address, let patch):
            applyControlStatePatch(address: address, patch: patch)
        case .diagnosticPacket:
            break
        }
    }

    private func handleNativeListeningModeChanged(address: String, mode: FfiAncMode) {
        let norm = Self.normMac(address)
        let paired = pairedDevices.first(where: { Self.normMac($0.address) == norm })
        let adv = paired.flatMap { matchedNearby(for: $0) }
            ?? nearbyDevices.first(where: { $0.classicMac.map(Self.normMac) == norm })
        let keys = noiseKeysFor(target: address, deviceId: adv?.id)
        let prevMode = nativeStates[norm]?.noiseControl?.mode ?? confirmedNoiseModes[norm]

        let existing = nativeStates[norm]
        nativeStates[norm] = FfiStatePatch(
            battery: existing?.battery,
            noiseControl: FfiNoiseControlState(mode: mode, level: nil, activeToggles: []),
            wear: existing?.wear,
            toggles: existing?.toggles
        )

        let now = Date()
        var blockedByPending = false
        for k in keys {
            if let pending = pendingNoiseSwitches[k], now < pending.deadline {
                if mode == pending.targetMode {
                    clearPendingNoiseSwitch(keys: keys, generation: pending.generation)
                } else {
                    blockedByPending = true
                }
            }
        }
        if !blockedByPending {
            for k in keys {
                confirmedNoiseModes[k] = mode
            }
        }

        if let idx = nearbyDevices.firstIndex(where: { dev in
            if let advId = adv?.id, dev.id == advId { return true }
            return dev.classicMac.map(Self.normMac) == norm
        }) {
            if nearbyDevices[idx].noiseControl?.mode != mode {
                var updated = nearbyDevices[idx]
                updated.noiseControl = FfiNoiseControlState(mode: mode, level: nil, activeToggles: [])
                nearbyDevices[idx] = updated
                popupController.update(device: updated, state: self)
            }
        }

        if prevMode != mode {
            let label = paired?.name ?? adv?.name ?? address
            appendLog(L10n.f("log.noise_synced", label, mode.displayTitle))
            if let rt = self.runtime {
                DispatchQueue.global(qos: .utility).async {
                    _ = rt.refreshNativeState(deviceIdOrAddress: address)
                }
            }
        }
    }

    private func applyControlStatePatch(address: String, patch: FfiStatePatch) {
        let norm = Self.normMac(address)
        let existing = nativeStates[norm]
        nativeStates[norm] = FfiStatePatch(
            battery: patch.battery ?? existing?.battery,
            noiseControl: patch.noiseControl ?? existing?.noiseControl,
            wear: patch.wear ?? existing?.wear,
            toggles: patch.toggles ?? existing?.toggles
        )

        guard let actualMode = patch.noiseControl?.mode else { return }
        let paired = pairedDevices.first(where: { Self.normMac($0.address) == norm })
        let adv = paired.flatMap { matchedNearby(for: $0) }
            ?? nearbyDevices.first(where: { $0.classicMac.map(Self.normMac) == norm })
        let keys = noiseKeysFor(target: address, deviceId: adv?.id)
        let alreadySynced = (existing?.noiseControl?.mode == actualMode)
            || (confirmedNoiseModes[norm] == actualMode)

        let now = Date()
        var blockedByPending = false
        for k in keys {
            if let pending = pendingNoiseSwitches[k], now < pending.deadline {
                if actualMode == pending.targetMode {
                    clearPendingNoiseSwitch(keys: keys, generation: pending.generation)
                } else {
                    blockedByPending = true
                }
            }
        }
        if !blockedByPending {
            for k in keys {
                confirmedNoiseModes[k] = actualMode
            }
        }
        if !alreadySynced {
            let label = paired?.name ?? adv?.name ?? address
            appendLog(L10n.f("log.noise_synced", label, actualMode.displayTitle))
        }
    }

    private func upsertDevice(_ device: FfiHeadphoneState) {
        if let idx = nearbyDevices.firstIndex(where: { $0.id == device.id }) {
            let old = nearbyDevices[idx]
            nearbyDevices[idx] = device
            if old.connection != .connected && device.connection == .connected {
                refreshPaired()
            }
            if old.battery != device.battery {
                LidPopLogger.debug("BLE", "电量更新: \(device.name) left=\(device.battery.left.map(String.init) ?? "-") right=\(device.battery.right.map(String.init) ?? "-") case=\(device.battery.caseBox.map(String.init) ?? "-") single=\(device.battery.single.map(String.init) ?? "-")")
            }
            if old.noiseControl?.mode != device.noiseControl?.mode, let mode = device.noiseControl?.mode {
                appendLog(L10n.f("log.noise_synced", device.name, mode.displayTitle))
            }
        } else {
            nearbyDevices.append(device)
            if device.connection == .connected {
                refreshPaired()
            }
            LidPopLogger.debug("BLE", "发现设备: \(device.name) id=\(device.id) rssi=\(device.rssi.map(String.init) ?? "-") mac=\(device.classicMac ?? "-")")
        }
    }

    private func appendLog(level: LidPopLogLevel = .info, kind: AppLogKind? = nil, _ text: String) {
        // 低于当前级别的不写文件，也不进界面里的最近日志
        guard LidPopLogger.isEnabled(level) else { return }
        switch level {
        case .debug: LidPopLogger.debug("APP", text)
        case .info: LidPopLogger.info("APP", text)
        case .error: LidPopLogger.error("APP", text)
        }
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        let resolvedKind = kind ?? (level == .error ? .error : .normal)
        logs.insert(
            AppLogEntry(
                timestamp: fmt.string(from: Date()),
                level: level,
                kind: resolvedKind,
                message: text
            ),
            at: 0
        )
        if logs.count > 20 {
            logs.removeLast(logs.count - 20)
        }
    }
}
