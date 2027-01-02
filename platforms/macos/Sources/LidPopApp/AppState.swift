import AppKit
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

/// Apple/Beats 已知蓝牙 productId 对应的形态与降噪能力真源（与设备名称及 BLE 广播解耦）
struct AppleProductSpec {
    let formFactor: FfiFormFactor
    /// Apple 经典蓝牙 productId（0x20xx）与 BLE 广播型号（0xXX20）高低字节互换
    let modelId: String?
    /// `[]` 表示明确无降噪；非空表示已知支持的模式；`nil` 表示未收录的新款 Apple 设备，交由 CoreAudio 'lstm' 判定
    let ancModes: [FfiAncMode]?

    static func resolve(paired: FfiPairedDevice) -> AppleProductSpec? {
        guard paired.vendorId == 0x004C, let pid = paired.productId else {
            return nil
        }
        let modelId = (pid >> 8) == 0x20 ? String(format: "0x%04X", pid.byteSwapped) : nil
        let ancBase: [FfiAncMode] = [.off, .noiseCancellation, .transparency]
        let ancAdaptive: [FfiAncMode] = [.off, .noiseCancellation, .transparency, .adaptive]

        switch pid {
        // 明确无降噪的入耳款：AirPods 1/2/3、AirPods 4 非降噪、Powerbeats Pro
        case 0x2002, 0x200F, 0x2013, 0x2019, 0x200B:
            return AppleProductSpec(formFactor: .twsWithCase, modelId: modelId, ancModes: [])
        // 支持 关闭/降噪/通透 的入耳款：AirPods Pro 1、Beats Studio Buds / Fit Pro / Studio Buds+
        case 0x200E, 0x2011, 0x2012, 0x2016:
            return AppleProductSpec(formFactor: .twsWithCase, modelId: modelId, ancModes: ancBase)
        // 支持 关闭/降噪/通透/自适应 的入耳款：AirPods Pro 2 (Lightning/USB-C)、AirPods 4 降噪版
        case 0x2014, 0x2024, 0x201B:
            return AppleProductSpec(formFactor: .twsWithCase, modelId: modelId, ancModes: ancAdaptive)
        // 支持 关闭/降噪/通透 的头戴款：AirPods Max (Lightning/USB-C)、Beats Studio Pro / Studio3 / Solo Pro
        case 0x200A, 0x201F, 0x2017, 0x2009, 0x200C:
            return AppleProductSpec(formFactor: .overEarSingle, modelId: modelId, ancModes: ancBase)
        default:
            // 其他 0x20xx 未收录新款：形态暂按入耳兜底，降噪能力留 nil 交由 CoreAudio 'lstm' 实测
            guard (pid >> 8) == 0x20 else { return nil }
            return AppleProductSpec(formFactor: .twsWithCase, modelId: modelId, ancModes: nil)
        }
    }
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
    /// 耳机电池历史数据采集开关
    @Published var batteryCollectionEnabled: Bool = true
    /// 各已配对设备的近 30 天电池轻量摘要（按归一化 MAC 索引）
    @Published var batterySummaries: [String: FfiBatteryDeviceSummary] = [:]
    /// 电池分析窗口当前选中的设备 MAC
    @Published var selectedBatteryMac: String? = nil
    /// 电池采样落盘版本号，驱动已打开的电池分析窗口自动刷新
    @Published var batteryDataRevision: UInt64 = 0

    private static let ignoredIdsKey = "lidpop.ignoredDeviceIds"
    private static let ignoredNamesKey = "lidpop.ignoredDeviceNames"
    private static let quietPresentationKey = "lidpop.quietDuringPresentation"
    private static let heroOverridesKey = "lidpop.heroProfileOverrides"
    private static let heroOverrideNamesKey = "lidpop.heroProfileOverrideNames"
    private static let lastClassicAutoRelaunchAtKey = "lidpop.lastClassicAutoRelaunchAt"
    /// 经典蓝牙会话异常触发静默自重启的跨进程冷却时间（10 分钟），防止极端环境下无限重启循环
    private static let classicAutoRelaunchCooldownSecs: TimeInterval = 600
    /// 重启拉起新实例时透传的旧进程 PID 参数名
    private static let waitForPidArgument = "--wait-for-pid"
    /// 单实例交接期间的轮询间隔（50ms）
    private static let singleInstancePollIntervalNs: UInt64 = 50_000_000
    /// 重启交接超过该时长（1.5s）旧实例仍未退出时，主动补发一次终止请求
    private static let relaunchTerminateFallbackSecs: TimeInterval = 1.5
    /// 单实例交接最长等待超时（5s），超时后仍继续初始化避免启动卡死
    private static let singleInstanceMaxWaitSecs: TimeInterval = 5.0
    /// 旧实例全部退出后再额外缓冲 200ms，给 RunningBoard 留出清理进程句柄的余量
    private static let runningBoardSettleDelayNs: UInt64 = 200_000_000

    private let hal = MacPlatformHal()
    private let skinManager = HeroSkinManager()
    private var runtime: LidPopRuntime?
    private let connectionWatcher = BluetoothConnectionWatcher()
    private let accessoryPowerMonitor = AccessoryPowerMonitor()
    private let bluetoothMonitor = BluetoothAvailabilityMonitor()
    private var isProbingBluetoothAuthorization = false
    private var isRelaunching = false
    private var hasFallbackClassicRecovery = false
    private var startupWaitTask: Task<Void, Never>?
    private let popupController = PopupWindowController()
    private let settingsController = SettingsWindowController()
    private let batteryWindowController = BatteryWindowController()
    private let batteryCoordinator = BatteryCollectionCoordinator()
    /// 各已连接设备原生电量的来源与充电位权威性（按归一化 MAC 索引）
    private var nativeBatteryMeta: [String: AppleNativeControlBridge.NativeBatteryMeta] = [:]
    private var lastBatterySummaryRefreshAt: Date? = nil
    private var lastBleBatteryCaptureAt: [String: Date] = [:]
    private var errorClearGeneration: UInt64 = 0
    private var noiseSwitchGeneration: UInt64 = 0
    private var lastQuietSyncAt: [String: Date] = [:]
    private var pendingDelayedSyncWork: DispatchWorkItem?
    private var isRefreshingPaired: Bool = false
    private var hasPendingPairedRefresh: Bool = false
    private var pendingAllowDelayedRetry: Bool = false
    private var hasCompletedInitialPairedLoad: Bool = false
    private var previousConnectedMacs: Set<String> = []
    /// 界面内主动点击"连接"按钮后临时抑制一次系统连接弹窗，用完即删
    private var suppressConnectPopupMacs: Set<String> = []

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
        prepareSingleInstanceThenSetupRuntime()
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
        batteryWindowController.updateLocalizedTitle()
        reloadSkins()
    }

    /// 展示已配对设备名，系统未返回名称时走本地化占位
    func displayPairedName(_ paired: FfiPairedDevice) -> String {
        let trimmed = paired.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L10n.t("common.unnamed_device") : paired.name
    }

    /// 统一解析附近广播设备展示名称：优先使用系统已配对名称，避免退回「AirPods 2」等型号默认名
    func displayName(for nearby: FfiHeadphoneState) -> String {
        if let paired = matchedPaired(for: nearby) {
            return displayPairedName(paired)
        }
        let trimmed = nearby.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L10n.t("common.unnamed_device") : nearby.name
    }

    /// 统一解析绑定记录展示名称：优先取当前实时系统配对名（兼容旧 bindings.json 缓存）
    func displayName(for binding: FfiDeviceBinding) -> String {
        let wantMac = Self.normMac(binding.pairedAddress)
        if let paired = pairedDevices.first(where: { Self.normMac($0.address) == wantMac }) {
            return displayPairedName(paired)
        }
        let trimmed = binding.pairedName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L10n.t("common.unnamed_device") : binding.pairedName
    }

    /// 按设备指纹解析展示名称，用于外观覆写列表等仅持有 deviceId 的场景
    func displayName(forDeviceId deviceId: String) -> String? {
        if let nearby = nearbyDevices.first(where: { $0.id == deviceId }) {
            return displayName(for: nearby)
        }
        if let binding = bindings.first(where: { $0.deviceId == deviceId }) {
            return displayName(for: binding)
        }
        return nil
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

    private static func parseWaitForPidArgument() -> pid_t? {
        let args = CommandLine.arguments
        guard let idx = args.firstIndex(of: waitForPidArgument), idx + 1 < args.count else {
            return nil
        }
        guard let rawPid = Int32(args[idx + 1]), rawPid > 0, rawPid != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        return rawPid
    }

    private nonisolated static func isProcessAlive(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 {
            return true
        }
        return errno != ESRCH
    }

    private static func otherRunningInstances(bundleId: String?, excluding selfPid: pid_t) -> [NSRunningApplication] {
        guard let bundleId, !bundleId.isEmpty else { return [] }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
            .filter { $0.processIdentifier != selfPid && !$0.isTerminated }
    }

    /// 在初始化 CoreBluetooth / IOBluetooth 之前，异步确保同 Bundle ID 的旧实例已经彻底退出，
    /// 避免双实例重叠导致 bluetoothd 调用 RunningBoard 查询报 Code=1，把 BLE 扫描降级成 DMN:0 无广播回调。
    private func prepareSingleInstanceThenSetupRuntime() {
        let selfPid = ProcessInfo.processInfo.processIdentifier
        let bundleId = Bundle.main.bundleIdentifier
        let waitPid = Self.parseWaitForPidArgument()
        let initialPeers = Self.otherRunningInstances(bundleId: bundleId, excluding: selfPid)

        var trackedPids = Set(initialPeers.map(\.processIdentifier))
        if let waitPid, Self.isProcessAlive(waitPid) {
            trackedPids.insert(waitPid)
        }

        // 普通冷启动没有旧实例，直接同步进 runtime 初始化，零延迟
        if trackedPids.isEmpty && waitPid == nil {
            setupRuntime()
            return
        }

        // 重启拉起时旧进程刚在我们进入 init() 前退完，给 RunningBoard 留 200ms 清理句柄
        if trackedPids.isEmpty, let waitPid {
            LidPopLogger.info("APP", "重启交接：旧实例 pid=\(waitPid) 已退出，缓冲 200ms 后初始化蓝牙运行时")
            startupWaitTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.runningBoardSettleDelayNs)
                guard let self, !Task.isCancelled else { return }
                self.startupWaitTask = nil
                self.setupRuntime()
            }
            return
        }

        if let waitPid {
            LidPopLogger.info("APP", "重启交接：等待旧实例退出后再初始化蓝牙，waitPid=\(waitPid) tracked=\(trackedPids.sorted())")
        } else {
            LidPopLogger.info("APP", "检测到同 Bundle ID 的旧实例正在运行，准备平滑结束旧实例后再初始化蓝牙，tracked=\(trackedPids.sorted())")
        }

        var terminateSentPids = Set<pid_t>()
        // 非重启交接指定的其他旧实例直接平滑结束；waitPid 先留给它自己完成 openApplication 回调里的 stopAndQuit()
        for peer in initialPeers where peer.processIdentifier != waitPid {
            terminateSentPids.insert(peer.processIdentifier)
            LidPopLogger.info("APP", "向旧实例 pid=\(peer.processIdentifier) 发送终止请求")
            peer.terminate()
        }

        startupWaitTask = Task { @MainActor [weak self] in
            let start = Date()
            let deadline = start.addingTimeInterval(Self.singleInstanceMaxWaitSecs)
            let fallbackDeadline = start.addingTimeInterval(Self.relaunchTerminateFallbackSecs)

            while true {
                guard let self, !Task.isCancelled else { return }
                let currentPeers = Self.otherRunningInstances(bundleId: bundleId, excluding: selfPid)
                for peer in currentPeers {
                    let pid = peer.processIdentifier
                    trackedPids.insert(pid)
                    if pid != waitPid && !terminateSentPids.contains(pid) {
                        terminateSentPids.insert(pid)
                        LidPopLogger.info("APP", "检测到新重叠实例 pid=\(pid)，发送终止请求")
                        peer.terminate()
                    }
                }

                let alivePids = Set(currentPeers.map(\.processIdentifier))
                    .union(trackedPids.filter { Self.isProcessAlive($0) })

                if alivePids.isEmpty {
                    try? await Task.sleep(nanoseconds: Self.runningBoardSettleDelayNs)
                    guard !Task.isCancelled else { return }
                    LidPopLogger.info("APP", "旧实例已全部退出，缓冲 200ms 后开始初始化蓝牙运行时")
                    self.startupWaitTask = nil
                    self.setupRuntime()
                    return
                }

                if Date() >= deadline {
                    LidPopLogger.error("APP", "等待旧实例退出超时（5s），残留 pids=\(alivePids.sorted())，继续初始化蓝牙运行时")
                    self.startupWaitTask = nil
                    self.setupRuntime()
                    return
                }

                if let waitPid,
                   Date() >= fallbackDeadline,
                   !terminateSentPids.contains(waitPid),
                   alivePids.contains(waitPid) {
                    terminateSentPids.insert(waitPid)
                    LidPopLogger.info("APP", "重启交接超过 1.5s 旧实例 pid=\(waitPid) 仍未退出，主动发送终止请求")
                    if let peer = currentPeers.first(where: { $0.processIdentifier == waitPid }) {
                        peer.terminate()
                    } else {
                        kill(waitPid, SIGTERM)
                    }
                }

                try? await Task.sleep(nanoseconds: Self.singleInstancePollIntervalNs)
            }
        }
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
            self.batteryCollectionEnabled = rt.isBatteryCollectionEnabled()
            self.batteryCoordinator.start(runtime: rt)
            self.refreshBatterySummaries()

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
            connectionWatcher.start(
                onChange: { [weak self] in
                    DispatchQueue.main.async {
                        self?.refreshPaired()
                    }
                },
                onNativeStateChanged: { [weak self] in
                    DispatchQueue.main.async {
                        self?.refreshPaired(allowDelayedRetry: false)
                    }
                },
                onClassicSessionUnsupported: { [weak self] in
                    DispatchQueue.main.async {
                        self?.handleClassicSessionUnsupported()
                    }
                },
                onBatteryTick: { [weak self] in
                    DispatchQueue.main.async {
                        self?.captureBatterySamples()
                    }
                }
            )
            accessoryPowerMonitor.start(debounce: 0.5) { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard self.pairedDevices.contains(where: { $0.connected && Self.isApplePaired($0) }) else {
                        return
                    }
                    self.refreshPaired(allowDelayedRetry: false)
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
            // 蓝牙恢复可用后立即同步一次配对设备列表
            refreshPaired()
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

    /// 当前是否从磁盘上真实存在的 .app 包运行（决定能否自动拉起新实例重启）
    var canAutoRelaunchApp: Bool {
        let bundleURL = Bundle.main.bundleURL
        return bundleURL.pathExtension == "app"
            && FileManager.default.fileExists(atPath: bundleURL.path)
    }

    /// 经典蓝牙会话连续卡在 .unsupported 且 BLE 仍正常时，尝试后台静默自重启恢复；
    /// 处于编辑或连接操作中则延后，无法自重启或仍在冷却期内则降级为菜单栏提示卡。
    private func handleClassicSessionUnsupported() {
        guard bluetoothAvailability == .ready, !isRelaunching, !hasFallbackClassicRecovery else { return }

        // 前台正在打开设置、电池窗口或执行连接/降噪操作时暂不重启，等下个采样周期再试
        if settingsController.isVisible || batteryWindowController.isVisible || pendingConnectDevice != nil || pendingNoiseDevice != nil {
            LidPopLogger.debug("APP", "经典蓝牙会话异常，但前台正在操作中，延后静默重启")
            return
        }

        guard canAutoRelaunchApp else {
            hasFallbackClassicRecovery = true
            LidPopLogger.error("APP", "经典蓝牙会话卡在 unsupported，且当前 .app 路径不可重启: \(Bundle.main.bundleURL.path)")
            handleBluetoothAvailability(.classicSessionResetRequired)
            return
        }

        let now = Date().timeIntervalSince1970
        let lastAt = UserDefaults.standard.double(forKey: Self.lastClassicAutoRelaunchAtKey)
        if lastAt > 0 && (now - lastAt) < Self.classicAutoRelaunchCooldownSecs {
            hasFallbackClassicRecovery = true
            let elapsed = Int(now - lastAt)
            LidPopLogger.error("APP", "经典蓝牙会话仍卡在 unsupported，距上次自动重启仅 \(elapsed)s，跳过静默重启并降级提示")
            handleBluetoothAvailability(.classicSessionResetRequired)
            return
        }

        UserDefaults.standard.set(now, forKey: Self.lastClassicAutoRelaunchAtKey)
        LidPopLogger.info("APP", "经典蓝牙会话被锁死在 unsupported，准备执行静默重启恢复")
        relaunchApp(silent: true)
    }

    /// 重启 LidPop：交给 LaunchServices 另起一个新实例，起来后再退出当前进程。
    /// 不用「子进程等退出再 open」：App 退出时系统会把它拉起的子进程一并清掉，脚本根本等不到 open（2026-12-17 实测）。
    func relaunchApp(silent: Bool = false) {
        guard !isRelaunching else { return }
        let bundleURL = Bundle.main.bundleURL
        guard canAutoRelaunchApp else {
            // swift run 之类的裸二进制或原目录已删除的 .app 没法自动拉起，只能提示手动重开
            LidPopLogger.error("APP", "当前 .app 不存在或非 bundle 启动，无法自动重启：\(bundleURL.path)")
            if silent {
                hasFallbackClassicRecovery = true
                handleBluetoothAvailability(.classicSessionResetRequired)
            } else {
                appendLog(level: .error, L10n.t("log.relaunch_unavailable"))
            }
            return
        }
        isRelaunching = true
        let configuration = NSWorkspace.OpenConfiguration()
        // 默认会直接激活正在运行的自己，必须显式要求新实例
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        // 告知新实例等待当前进程彻底退出后再初始化蓝牙，避免双实例重叠触发 bluetoothd RBSRequestErrorDomain Code=1
        configuration.arguments = [Self.waitForPidArgument, "\(ProcessInfo.processInfo.processIdentifier)"]
        if silent {
            LidPopLogger.info("APP", "准备静默重启 LidPop：\(bundleURL.path)")
        } else {
            LidPopLogger.info("APP", "准备重启 LidPop：\(bundleURL.path)")
        }
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { [weak self] _, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.isRelaunching = false
                    LidPopLogger.error("APP", "拉起新实例失败：\(error.localizedDescription)")
                    if silent {
                        self.hasFallbackClassicRecovery = true
                        self.handleBluetoothAvailability(.classicSessionResetRequired)
                    } else {
                        self.appendLog(level: .error, L10n.t("log.relaunch_unavailable"))
                    }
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

    /// 精确判断指定设备当前是否为系统默认音频输出（仅匹配蓝牙 MAC UID，严禁回退名称）
    func isDefaultOutput(mac: String?) -> Bool {
        guard let mac, !mac.isEmpty else { return false }
        let macDash = mac.uppercased().replacingOccurrences(of: ":", with: "-")
        return !defaultOutputUID.isEmpty && defaultOutputUID.uppercased().contains(macDash)
    }

    /// 菜单栏外露最低电量徽章（优先当前默认输出/已连接耳机）
    var menuBarBatteryBadge: (percent: Int, isLow: Bool, isOverEar: Bool)? {
        let connected = sortedPairedDevices.filter(\.connected)
        guard !connected.isEmpty else { return nil }
        let preferred = connected.first { p in
            isDefaultOutput(mac: p.address)
        } ?? connected.first
        guard let target = preferred else { return nil }
        let adv = matchedNearby(for: target)
        guard let bat = displayBattery(for: target, adv: adv) else { return nil }
        let overEar = isOverEar(for: target, adv: adv, battery: bat)
        let minVal: UInt8?
        if let s = bat.single {
            minVal = s
        } else {
            let buds = [bat.left, bat.right].compactMap { $0 }
            minVal = buds.min() ?? bat.caseBox
        }
        guard let pct = minVal else { return nil }
        return (Int(pct), pct <= 20, overEar)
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
            var batteryMetas: [String: AppleNativeControlBridge.NativeBatteryMeta] = [:]
            var syncedKeys: [String] = []

            for dev in list where dev.connected {
                let norm = Self.normMac(dev.address)
                if dev.vendorId == 0x004C {
                    if let patch = rt.refreshNativeState(deviceIdOrAddress: dev.address) {
                        patches[norm] = patch
                        if patch.battery != nil,
                           let meta = appleControl.lastBatteryMeta(address: dev.address) {
                            batteryMetas[norm] = meta
                        }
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

            let iopsChanged = Self.syncAppleBindingsFromIops(pairedList: list, runtime: rt)
            let nearbySnapshot = rt.listDevices()
            let xiaomiChanged = Self.syncXiaomiBindingsFromClassicMac(
                pairedList: list,
                nearbyList: nearbySnapshot,
                runtime: rt
            )
            let namesChanged = Self.syncBindingNames(pairedList: list, runtime: rt)
            let bindingsChanged = iopsChanged || xiaomiChanged || namesChanged

            DispatchQueue.main.async {
                guard let self else { return }
                defer { self.finishPairedRefreshAndDrainPending() }
                if self.pairedDevices != list {
                    self.pairedDevices = list
                }
                if !list.isEmpty && self.bluetoothAvailability == .classicSessionResetRequired {
                    self.hasFallbackClassicRecovery = false
                    self.handleBluetoothAvailability(.ready)
                }
                if bindingsChanged {
                    self.refreshBindings()
                }
                // 清理已断开或已移除设备的本地缓存，防止关机后残留佩戴/电量/降噪旧状态
                let connectedMacs = Set(list.filter(\.connected).map { Self.normMac($0.address) })
                let disconnectedMacs = Set(list.filter { !$0.connected }.map { Self.normMac($0.address) })
                for key in Array(self.nativeStates.keys) where !connectedMacs.contains(key) {
                    self.nativeStates.removeValue(forKey: key)
                }
                for key in Array(self.nativeBatteryMeta.keys) where !connectedMacs.contains(key) {
                    self.nativeBatteryMeta.removeValue(forKey: key)
                }
                for key in Array(self.lastQuietSyncAt.keys) where !connectedMacs.contains(key) {
                    self.lastQuietSyncAt.removeValue(forKey: key)
                }
                for key in disconnectedMacs {
                    self.confirmedNoiseModes.removeValue(forKey: key)
                    self.suppressConnectPopupMacs.remove(key)
                }
                for k in syncedKeys {
                    self.lastQuietSyncAt[k] = Date()
                }
                for (k, v) in patches {
                    if self.nativeStates[k] != v {
                        self.nativeStates[k] = v
                    }
                    if let meta = batteryMetas[k] {
                        self.nativeBatteryMeta[k] = meta
                    } else {
                        // 本轮未拿到明确原生元信息时清除旧权威标记，避免过期 IOPS 权威位污染非权威快照
                        self.nativeBatteryMeta.removeValue(forKey: k)
                    }
                    if let mode = v.noiseControl?.mode {
                        let isPending = self.pendingNoiseSwitches[k].map { Date() < $0.deadline } ?? false
                        if !isPending && self.confirmedNoiseModes[k] != mode {
                            self.confirmedNoiseModes[k] = mode
                        }
                    }
                }
                self.refreshAudioNames()
                self.captureBatterySamples()

                if !self.hasCompletedInitialPairedLoad {
                    self.previousConnectedMacs = connectedMacs
                    self.hasCompletedInitialPairedLoad = true
                } else {
                    let newlyDisconnectedMacs = self.previousConnectedMacs.subtracting(connectedMacs)
                    for mac in newlyDisconnectedMacs {
                        if let paired = list.first(where: { Self.normMac($0.address) == mac }) {
                            self.recordBatteryDisconnectBoundary(for: paired)
                        }
                    }
                    let newlyConnected = list.filter {
                        $0.connected && !self.previousConnectedMacs.contains(Self.normMac($0.address))
                    }
                    self.previousConnectedMacs = connectedMacs
                    if let firstNew = newlyConnected.first {
                        self.presentConnectionPopupIfNeeded(for: firstNew)
                    }
                    for mac in connectedMacs {
                        self.suppressConnectPopupMacs.remove(mac)
                    }
                }

                // 若刚连上的支持降噪 Apple 设备尚未注册完 CoreAudio 'lstm'，1.2 秒后补查一次
                if allowDelayedRetry {
                    let missingAppleMode = list.contains { dev in
                        guard dev.connected, Self.isApplePaired(dev) else { return false }
                        // 明确无降噪的型号（如 AirPods 2）不会注册 CoreAudio 'lstm'，跳过无意义补查
                        if let knownModes = AppleProductSpec.resolve(paired: dev)?.ancModes, knownModes.isEmpty {
                            return false
                        }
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
        let suppressMac = resolvePairedMacForConnect(target: target)
        if let suppressMac {
            suppressConnectPopupMacs.insert(suppressMac)
        }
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
                self.captureBatterySamples()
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
                    if let suppressMac {
                        self.suppressConnectPopupMacs.remove(suppressMac)
                    }
                    self.pendingConnectDevice = nil
                    let friendly = self.friendlyErrorMessage(error, action: .connect)
                    self.statusState = .error(friendly)
                    self.showPopupError(friendly)
                    self.appendLog(level: .error, L10n.f("log.connect_failed", label, error.localizedDescription))
                }
            }
        }
    }

    private func resolvePairedMacForConnect(target: String) -> String? {
        let normTarget = Self.normMac(target)
        if pairedDevices.contains(where: { Self.normMac($0.address) == normTarget }) {
            return normTarget
        }
        if let binding = bindings.first(where: { $0.deviceId == target }) {
            return Self.normMac(binding.pairedAddress)
        }
        if let nearby = nearbyDevices.first(where: { $0.id == target }) {
            if let mac = nearby.classicMac {
                return Self.normMac(mac)
            }
            if let paired = matchedPaired(for: nearby) {
                return Self.normMac(paired.address)
            }
        }
        if target.contains(":") || target.contains("-") {
            return normTarget
        }
        return nil
    }

    /// 蓝牙刚连上 Mac 时弹出卡片：展示自定义名字、1% 原生电量与当前降噪态，并与开盖弹窗去重
    private func presentConnectionPopupIfNeeded(for paired: FfiPairedDevice) {
        let norm = Self.normMac(paired.address)
        if suppressConnectPopupMacs.remove(norm) != nil {
            return
        }
        if quietDuringPresentation && PresentationGuard.isScreenCaptured() {
            appendLog(L10n.f("log.presentation_quiet", displayPairedName(paired)))
            return
        }
        let boundId = bindings.first(where: { Self.normMac($0.pairedAddress) == norm })?.deviceId
        let pairedLabel = displayPairedName(paired)
        if popupController.isShowing(deviceId: boundId, mac: norm) {
            LidPopLogger.debug("APP", "已有对应设备的弹窗在展示，跳过连接弹窗: \(pairedLabel)")
            return
        }
        let stateModel = previewState(for: paired)
        let dismissSecs = Int(runtime?.getConfig().proximity.popupAutoDismissSecs ?? 6)
        LidPopLogger.debug("APP", "系统连接触发弹窗: \(pairedLabel) addr=\(paired.address) id=\(stateModel.id)")
        popupController.show(device: stateModel, state: self, autoDismissSecs: dismissSecs)
        appendLog(kind: .popupTriggered, L10n.f("log.popup_triggered", pairedLabel, stateModel.rssi.map { "\($0) dBm" } ?? "-"))
    }

    /// 通过系统 powerd (IOPS) 精确读取已连接 Apple 耳机的 CoreBluetooth UUID 并写入绑定表，
    /// 零猜测成本，连接一次即可让未连接开盖弹窗精确只弹自己的耳机
    private nonisolated static func syncAppleBindingsFromIops(
        pairedList: [FfiPairedDevice],
        runtime: LidPopRuntime
    ) -> Bool {
        let connectedApple = pairedList.filter { $0.connected && isApplePaired($0) }
        guard !connectedApple.isEmpty else { return false }

        let iopsAccessories = AccessoryPowerMonitor.readConnectedAppleAccessories()
        guard !iopsAccessories.isEmpty else { return false }

        let currentBindings = runtime.listBindings()
        var changed = false

        for ident in iopsAccessories {
            let pid = ident.productId
            guard (pid >> 8) == 0x20 else { continue }
            let modelHex = String(format: "%04x", pid.byteSwapped)
            let deviceId = "apple:\(modelHex):\(ident.accessoryUuid)"

            // 仅按 (vendorId, productId) 精确匹配；多副同型号同时在线时不按名称猜配
            let pidMatches = connectedApple.filter { $0.productId == pid }
            guard pidMatches.count == 1, let paired = pidMatches.first else { continue }

            let normPairedMac = normMac(paired.address)
            let alreadyBound = currentBindings.contains {
                $0.deviceId == deviceId
                    && normMac($0.pairedAddress) == normPairedMac
                    && $0.pairedName == paired.name
            }
            if alreadyBound {
                continue
            }

            // 重新配对后 UUID 若变化，先清掉同 MAC 下的旧 apple: 绑定
            let staleBindings = currentBindings.filter {
                normMac($0.pairedAddress) == normPairedMac
                    && $0.deviceId != deviceId
                    && $0.deviceId.hasPrefix("apple:")
            }
            for stale in staleBindings {
                try? runtime.unbindDevice(deviceId: stale.deviceId)
            }

            do {
                try runtime.bindDevice(deviceId: deviceId, pairedAddress: paired.address, pairedName: paired.name)
                changed = true
                LidPopLogger.info("APP", "IOPS 自动精确绑定 Apple 耳机: \(paired.name) (\(paired.address)) <-> \(deviceId)")
            } catch {
                LidPopLogger.error("APP", "IOPS 自动绑定失败 \(paired.name): \(error.localizedDescription)")
            }
        }
        return changed
    }

    /// 把携带精确经典蓝牙 MAC（如 0xFF00）的小米广播自动绑定到对应系统已配对设备，
    /// 同步解锁「已绑定开盖直弹」与离线品牌/型号还原（并顺手清理同 MAC 下的旧 12 位指纹）
    private nonisolated static func syncXiaomiBindingsFromClassicMac(
        pairedList: [FfiPairedDevice],
        nearbyList: [FfiHeadphoneState],
        runtime: LidPopRuntime
    ) -> Bool {
        guard !pairedList.isEmpty, !nearbyList.isEmpty else { return false }
        var pairedByMac: [String: FfiPairedDevice] = [:]
        for p in pairedList {
            pairedByMac[normMac(p.address)] = p
        }
        let currentBindings = runtime.listBindings()
        var changed = false
        for adv in nearbyList {
            guard adv.brand.lowercased() == "xiaomi",
                  let mac = adv.classicMac.map(normMac),
                  let paired = pairedByMac[mac] else {
                continue
            }
            let alreadyBound = currentBindings.contains {
                $0.deviceId == adv.id && normMac($0.pairedAddress) == mac
            }
            if alreadyBound {
                continue
            }
            let staleBindings = currentBindings.filter {
                normMac($0.pairedAddress) == mac
                    && $0.deviceId != adv.id
                    && $0.deviceId.hasPrefix("xiaomi:")
            }
            for stale in staleBindings {
                try? runtime.unbindDevice(deviceId: stale.deviceId)
            }
            do {
                try runtime.bindDevice(deviceId: adv.id, pairedAddress: paired.address, pairedName: paired.name)
                changed = true
                LidPopLogger.info("APP", "classic_mac 自动精确绑定小米耳机: \(paired.name) (\(paired.address)) <-> \(adv.id)")
            } catch {
                LidPopLogger.error("APP", "小米自动绑定失败 \(paired.name): \(error.localizedDescription)")
            }
        }
        return changed
    }

    /// 同步绑定表里缓存的系统配对名，用户在系统设置改名或旧版本遗留固件名时自动修正落盘
    private nonisolated static func syncBindingNames(
        pairedList: [FfiPairedDevice],
        runtime: LidPopRuntime
    ) -> Bool {
        var pairedByMac: [String: FfiPairedDevice] = [:]
        for p in pairedList {
            pairedByMac[normMac(p.address)] = p
        }
        var changed = false
        for binding in runtime.listBindings() {
            guard let paired = pairedByMac[normMac(binding.pairedAddress)] else { continue }
            let trimmed = paired.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, paired.name != binding.pairedName else { continue }
            do {
                try runtime.bindDevice(
                    deviceId: binding.deviceId,
                    pairedAddress: paired.address,
                    pairedName: paired.name
                )
                changed = true
                LidPopLogger.info("APP", "同步绑定设备系统名称: \(binding.pairedName) -> \(paired.name) (\(paired.address))")
            } catch {
                LidPopLogger.error("APP", "同步绑定设备名称失败 \(paired.name): \(error.localizedDescription)")
            }
        }
        return changed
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
                self.captureBatterySamples()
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
        let appleControl = self.hal.appleControl
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try rt.setNoiseMode(deviceIdOrAddress: target, mode: mode)
                let refreshed = rt.refreshNativeState(deviceIdOrAddress: target)
                let refreshedMeta = (refreshed?.battery != nil) ? appleControl.lastBatteryMeta(address: target) : nil
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingNoiseDevice = nil
                    self.clearPopupError()
                    if let refreshed {
                        let targetNorm = Self.normMac(target)
                        self.nativeStates[targetNorm] = refreshed
                        if let refreshedMeta {
                            self.nativeBatteryMeta[targetNorm] = refreshedMeta
                        } else {
                            self.nativeBatteryMeta.removeValue(forKey: targetNorm)
                        }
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
                    self.popupController.refreshHeightIfVisible()

                    // 对不主动推送降噪状态的设备，700ms 后补查一次原生状态
                    let rtRef = rt
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.7) { [weak self] in
                        let latePatch = rtRef.refreshNativeState(deviceIdOrAddress: target)
                        let lateMeta = (latePatch?.battery != nil) ? appleControl.lastBatteryMeta(address: target) : nil
                        DispatchQueue.main.async {
                            guard let self, let latePatch else { return }
                            let targetNorm = Self.normMac(target)
                            self.nativeStates[targetNorm] = latePatch
                            if let lateMeta {
                                self.nativeBatteryMeta[targetNorm] = lateMeta
                            } else {
                                self.nativeBatteryMeta.removeValue(forKey: targetNorm)
                            }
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

    /// 读取设备当前完整的降噪控制状态（包含模式、档位与激活子开关）
    func effectiveNoiseControlState(deviceId: String?, mac: String?, adv: FfiHeadphoneState?, native: FfiStatePatch?) -> FfiNoiseControlState? {
        guard let mode = effectiveNoiseMode(deviceId: deviceId, mac: mac, adv: adv, native: native) else {
            return nil
        }
        let nativeState = native?.noiseControl.flatMap { $0.mode == mode ? $0 : nil }
        let advState = adv?.noiseControl.flatMap { $0.mode == mode ? $0 : nil }
        return FfiNoiseControlState(
            mode: mode,
            level: nativeState?.level ?? advState?.level,
            activeToggles: nativeState?.activeToggles ?? advState?.activeToggles ?? []
        )
    }

    /// 在后台切换具体降噪档位（例如小米 ID 11 的轻度/均衡/深度）
    func setNoiseLevel(target: String, label: String, mode: FfiAncMode, level: UInt8, levelTitle: String, deviceId: String? = nil) {
        guard let rt = self.runtime else { return }
        clearPopupError()
        let norm = Self.normMac(target)
        pendingNoiseDevice = target
        statusState = .switchingNoise(label)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try rt.setNoiseLevel(deviceIdOrAddress: target, mode: mode, level: level)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingNoiseDevice = nil
                    self.clearPopupError()
                    let existing = self.nativeStates[norm]
                    // 先本地反映目标档位与关闭自适应子开关，避免耳机推回前视觉停留旧档位
                    self.nativeStates[norm] = FfiStatePatch(
                        battery: existing?.battery,
                        noiseControl: FfiNoiseControlState(mode: mode, level: level, activeToggles: []),
                        wear: existing?.wear,
                        toggles: existing?.toggles
                    )
                    self.statusState = .noiseSwitchRequested(label, mode)
                    self.appendLog(L10n.f("log.noise_level_requested", label, levelTitle))
                    self.popupController.refreshHeightIfVisible()
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingNoiseDevice = nil
                    let friendly = self.friendlyErrorMessage(error, action: .switchNoise)
                    self.statusState = .error(friendly)
                    self.showPopupError(friendly)
                    self.appendLog(level: .error, L10n.f("log.noise_level_failed", label, error.localizedDescription))
                }
            }
        }
    }

    /// 在降噪模式下开关自适应降噪（小米走 auto_noise 子开关，不改动顶层模式）
    func setAutoNoise(target: String, label: String, enabled: Bool, deviceId: String? = nil) {
        guard let rt = self.runtime else { return }
        clearPopupError()
        let norm = Self.normMac(target)
        let adaptiveTitle = L10n.t("anc.level.adaptive")
        pendingNoiseDevice = target
        statusState = .switchingNoise(label)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try rt.setToggle(deviceIdOrAddress: target, key: "auto_noise", enabled: enabled)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingNoiseDevice = nil
                    self.clearPopupError()
                    let existing = self.nativeStates[norm]
                    let prev = existing?.noiseControl
                    let activeToggles = enabled ? ["auto_noise"] : []
                    self.nativeStates[norm] = FfiStatePatch(
                        battery: existing?.battery,
                        noiseControl: FfiNoiseControlState(
                            mode: .noiseCancellation,
                            level: prev?.level,
                            activeToggles: activeToggles
                        ),
                        wear: existing?.wear,
                        toggles: existing?.toggles
                    )
                    self.statusState = .noiseSwitchRequested(label, .noiseCancellation)
                    self.appendLog(L10n.f("log.noise_level_requested", label, adaptiveTitle))
                    self.popupController.refreshHeightIfVisible()
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingNoiseDevice = nil
                    let friendly = self.friendlyErrorMessage(error, action: .switchNoise)
                    self.statusState = .error(friendly)
                    self.showPopupError(friendly)
                    self.appendLog(level: .error, L10n.f("log.noise_level_failed", label, error.localizedDescription))
                }
            }
        }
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
            case .ConnectTimeout:
                return L10n.t("error.connect_timeout")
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
        startupWaitTask?.cancel()
        startupWaitTask = nil
        hal.appleControl.stopListeningModeMonitor()
        accessoryPowerMonitor.stop()
        batteryCoordinator.stop()
        connectionWatcher.stop()
        runtime?.stop()
        NSApplication.shared.terminate(nil)
    }

    func openSettings() {
        settingsController.show(state: self)
    }

    func openBatteryAnalytics(mac: String? = nil) {
        refreshBatterySummaries()
        batteryWindowController.show(state: self, selectedMac: mac)
    }

    func refreshBatterySummaries() {
        guard let rt = self.runtime else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let list = rt.listBatteryDevices()
            var map: [String: FfiBatteryDeviceSummary] = [:]
            for item in list {
                map[Self.normMac(item.mac)] = item
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.batterySummaries = map
                self.lastBatterySummaryRefreshAt = Date()
            }
        }
    }

    func loadBatteryReport(mac: String, range: FfiBatteryTimeRange) -> FfiBatteryReport? {
        runtime?.getBatteryReport(mac: mac, range: range)
    }

    func loadBatterySessionTimeline(mac: String, startMs: UInt64, endMs: UInt64) -> FfiSessionTimelineSlice? {
        runtime?.getBatterySessionTimeline(mac: mac, sessionStartMs: startMs, sessionEndMs: endMs)
    }

    func loadLiveBatteryEstimate(mac: String, input: FfiLiveBatteryInput, range: FfiBatteryTimeRange) -> FfiLiveBatteryEstimate? {
        runtime?.estimateLiveBattery(mac: mac, input: input, range: range)
    }

    /// 异步计算顶部「此刻状态」预计剩余时长（避免主线程同步读盘与抢占 battery_store 锁）
    func loadLiveBatteryEstimateAsync(
        mac: String,
        input: FfiLiveBatteryInput,
        range: FfiBatteryTimeRange,
        completion: @escaping @MainActor (FfiLiveBatteryEstimate?) -> Void
    ) {
        guard let rt = runtime else {
            completion(nil)
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let est = rt.estimateLiveBattery(mac: mac, input: input, range: range)
            Task { @MainActor in
                completion(est)
            }
        }
    }

    /// 异步单次加载电池分析报告、实时剩余估算与可选的会话四轨切片（彻底避免主线程同步读盘与重复计算）
    func loadBatteryDashboardAsync(
        mac: String,
        range: FfiBatteryTimeRange,
        liveSnapshot: LiveDeviceBatterySnapshot?,
        fallbackFormFactor: FfiFormFactor,
        preferredSession: BatterySessionKey?,
        completion: @escaping @MainActor (FfiBatteryReport, FfiLiveBatteryEstimate?, BatterySessionKey?, FfiSessionTimelineSlice?) -> Void
    ) {
        guard let rt = runtime else { return }
        let coreAudio = hal.coreAudio
        DispatchQueue.global(qos: .utility).async {
            let liveInput: FfiLiveBatteryInput? = liveSnapshot.map { snap in
                let activity = snap.isConnected
                    ? coreAudio.audioActivity(mac: snap.mac)
                    : (outputRunning: false, inputRunning: false)
                return FfiLiveBatteryInput(
                    battery: snap.battery,
                    formFactor: snap.formFactor,
                    precision: snap.precision,
                    audioActive: activity.outputRunning,
                    micActive: activity.inputRunning,
                    ancMode: snap.ancMode
                )
            }
            // Rust 侧 getBatteryReportWithLive 在 liveInput == nil 时已复用刚算好的 report.lastKnownPoint 计算离线参考估算，
            // 无需二次全盘读取与二次 build_report。
            let combined = rt.getBatteryReportWithLive(mac: mac, range: range, liveInput: liveInput)
            let resolvedLive = combined.liveEstimate
            let chosenSession: FfiBatterySession? = {
                if let pref = preferredSession,
                   let hit = combined.report.sessions.first(where: { $0.selectionKey == pref }) {
                    return hit
                }
                return combined.report.sessions.first(where: { $0.isValid }) ?? combined.report.sessions.first
            }()
            let slice = chosenSession.map {
                rt.getBatterySessionTimeline(mac: mac, sessionStartMs: $0.startMs, sessionEndMs: $0.endMs)
            }
            let key = chosenSession?.selectionKey
            Task { @MainActor in
                completion(combined.report, resolvedLive, key, slice)
            }
        }
    }

    func loadBatterySessionTimelineAsync(
        mac: String,
        startMs: UInt64,
        endMs: UInt64,
        completion: @escaping @MainActor (FfiSessionTimelineSlice?) -> Void
    ) {
        guard let rt = runtime else {
            completion(nil)
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let slice = rt.getBatterySessionTimeline(mac: mac, sessionStartMs: startMs, sessionEndMs: endMs)
            Task { @MainActor in
                completion(slice)
            }
        }
    }

    /// 供顶部「此刻状态」硬件条读取的实时设备快照
    struct LiveDeviceBatterySnapshot {
        let mac: String
        let name: String
        let isConnected: Bool
        let formFactor: FfiFormFactor
        let battery: FfiBatteryInfo
        let precision: FfiBatteryPrecision
        let ancMode: FfiAncMode?
        let wear: FfiWearState?
    }

    /// 统一多源电量融合入口：展示层（displayBattery）与入库层（resolveBatteryContext）共用同一套权威与互斥策略
    private func fuseBattery(
        for paired: FfiPairedDevice,
        adv: FfiHeadphoneState?,
        nowMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000.0)
    ) -> FusedBatteryResult? {
        let norm = Self.normMac(paired.address)
        let native = nativeStates[norm]
        let binding = bindings.first(where: { Self.normMac($0.pairedAddress) == norm })
        let isApple = Self.isApplePaired(paired, binding: binding)
        let appleSpec = AppleProductSpec.resolve(paired: paired)
        let modelId = appleSpec?.modelId ?? adv?.modelId ?? Self.parseModelId(fromDeviceId: binding?.deviceId)
        let normalizedModelHex = modelId?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .replacingOccurrences(of: "0X", with: "")
        let blePrecision: BatteryObservationPrecision = (isApple && normalizedModelHex != "1720")
            ? .coarse10Pct
            : .exact1Pct
        let overEar = isOverEar(for: paired, adv: adv, battery: native?.battery ?? adv?.battery)
        let capabilities = BatteryCapabilities(
            blePrecision: blePrecision,
            hasControlChargingBits: !isApple,
            supportsChargingWhileWorn: overEar
        )

        let primaryObs: BatteryObservation? = {
            guard paired.connected, let nativeBat = native?.battery else { return nil }
            let snapshot = BatterySnapshot(ffi: nativeBat)
            guard snapshot.hasAnyValue else { return nil }
            let meta = nativeBatteryMeta[norm]
            let source: BatteryObservationSource
            let authoritative: Bool
            if let meta {
                source = BatteryObservationSource(ffi: meta.source)
                authoritative = meta.chargingAuthoritative
            } else if isApple {
                // 未拿到明确 IOPS 元信息时保守按 IOBT 非权威处理，避免把缺失充电位当权威
                source = .nativeIobt
                authoritative = false
            } else {
                source = .controlChannel
                authoritative = capabilities.hasControlChargingBits
            }
            return BatteryObservation(
                battery: snapshot,
                source: source,
                precision: .exact1Pct,
                chargingAuthoritative: authoritative,
                observedAtMs: nowMs
            )
        }()

        let auxiliaryObs: BatteryObservation? = {
            guard let adv else { return nil }
            let snapshot = BatterySnapshot(ffi: adv.battery)
            guard snapshot.hasAnyValue else { return nil }
            return BatteryObservation(
                battery: snapshot,
                source: .bleAdv,
                precision: blePrecision,
                chargingAuthoritative: false,
                observedAtMs: adv.lastSeenMs > 0 ? adv.lastSeenMs : nil
            )
        }()

        let wear = displayWear(for: paired, adv: adv).map(BatteryWearSnapshot.init(ffi:))
        return BatteryFusionPolicy.fuse(
            primary: primaryObs,
            auxiliary: auxiliaryObs,
            wear: wear,
            capabilities: capabilities,
            nowMs: nowMs
        )
    }

    private func resolveBatteryContext(
        for paired: FfiPairedDevice,
        includeDisplayCaseFallback: Bool = false
    ) -> (
        name: String,
        brand: String,
        modelId: String?,
        formFactor: FfiFormFactor,
        source: FfiBatterySource,
        precision: FfiBatteryPrecision,
        battery: FfiBatteryInfo,
        ancMode: FfiAncMode?,
        wear: FfiWearState?
    )? {
        let norm = Self.normMac(paired.address)
        let adv = matchedNearby(for: paired)
        let native = nativeStates[norm]
        let binding = bindings.first(where: { Self.normMac($0.pairedAddress) == norm })
        let isApple = Self.isApplePaired(paired, binding: binding)
        let appleSpec = AppleProductSpec.resolve(paired: paired)
        let wear = displayWear(for: paired, adv: adv)

        guard let fused = fuseBattery(for: paired, adv: adv) else {
            return nil
        }
        let resolvedSnapshot: BatterySnapshot
        if includeDisplayCaseFallback {
            resolvedSnapshot = fused.displayBattery
        } else if let sampleSnap = fused.sampleBattery {
            resolvedSnapshot = sampleSnap
        } else {
            return nil
        }
        let battery = resolvedSnapshot.toFfi()
        let source = fused.source.toFfi()
        let precision = fused.precision.toFfi()

        let brand = adv?.brand ?? (isApple ? "apple" : (Self.isXiaomiPaired(paired, binding: binding) ? "xiaomi" : "unknown"))
        let modelId = appleSpec?.modelId ?? adv?.modelId ?? Self.parseModelId(fromDeviceId: binding?.deviceId)
        let ff: FfiFormFactor = isOverEar(for: paired, adv: adv, battery: battery) ? .overEarSingle : .twsWithCase
        let ancMode = effectiveNoiseMode(deviceId: adv?.id, mac: paired.address, adv: adv, native: native)
        return (displayPairedName(paired), brand, modelId, ff, source, precision, battery, ancMode, wear)
    }

    func liveBatterySnapshot(forMac mac: String) -> LiveDeviceBatterySnapshot? {
        let want = Self.normMac(mac)
        guard let paired = pairedDevices.first(where: { Self.normMac($0.address) == want }),
              let ctx = resolveBatteryContext(for: paired, includeDisplayCaseFallback: true) else {
            return nil
        }
        return LiveDeviceBatterySnapshot(
            mac: paired.address,
            name: ctx.name,
            isConnected: paired.connected,
            formFactor: ctx.formFactor,
            battery: ctx.battery,
            precision: ctx.precision,
            ancMode: ctx.ancMode,
            wear: ctx.wear
        )
    }

    /// 异步查询指定设备当前 CoreAudio 输出/输入活跃态（单次遍历音频设备，避免阻塞主线程）
    func fetchLiveAudioActivity(mac: String, completion: @escaping @MainActor (Bool, Bool) -> Void) {
        let coreAudio = hal.coreAudio
        DispatchQueue.global(qos: .utility).async {
            let activity = coreAudio.audioActivity(mac: mac)
            Task { @MainActor in
                completion(activity.outputRunning, activity.inputRunning)
            }
        }
    }

    func setBatteryCollectionEnabled(_ enabled: Bool) {
        guard let rt = self.runtime else { return }
        do {
            try rt.setBatteryCollectionEnabled(enabled: enabled)
            batteryCollectionEnabled = enabled
        } catch {
            LidPopLogger.error("BATTERY", "更新电池采集开关失败: \(error.localizedDescription)")
        }
    }

    func resetBatteryBaseline(mac: String) {
        guard let rt = self.runtime else { return }
        do {
            try rt.resetBatteryBaseline(mac: mac)
            refreshBatterySummaries()
        } catch {
            LidPopLogger.error("BATTERY", "重置电池基线失败: \(error.localizedDescription)")
        }
    }

    func setBatterySessionExcluded(mac: String, startMs: UInt64, excluded: Bool) {
        guard let rt = self.runtime else { return }
        do {
            try rt.setBatterySessionExcluded(mac: mac, sessionStartMs: startMs, excluded: excluded)
            refreshBatterySummaries()
        } catch {
            LidPopLogger.error("BATTERY", "更新会话排除状态失败: \(error.localizedDescription)")
        }
    }

    func exportBatteryData(mac: String, format: FfiBatteryExportFormat) -> String? {
        guard let rt = self.runtime else { return nil }
        do {
            return try rt.exportBatteryData(mac: mac, format: format)
        } catch {
            LidPopLogger.error("BATTERY", "导出电池数据失败: \(error.localizedDescription)")
            return nil
        }
    }

    func clearBatteryData(mac: String) {
        guard let rt = self.runtime else { return }
        do {
            try rt.clearBatteryData(mac: mac)
            refreshBatterySummaries()
        } catch {
            LidPopLogger.error("BATTERY", "清空电池数据失败: \(error.localizedDescription)")
        }
    }

    /// 按当前已配对设备快照采集电池与工况数据（仅采我的设备，忽略陌生 BLE 广播）
    func captureBatterySamples() {
        guard batteryCollectionEnabled, runtime != nil else { return }
        var pending: [(paired: FfiPairedDevice, name: String, brand: String, modelId: String?, formFactor: FfiFormFactor, source: FfiBatterySource, precision: FfiBatteryPrecision, battery: FfiBatteryInfo, ancMode: FfiAncMode?, wear: FfiWearState?)] = []

        for paired in pairedDevices {
            guard let ctx = resolveBatteryContext(for: paired) else { continue }
            pending.append((paired, ctx.name, ctx.brand, ctx.modelId, ctx.formFactor, ctx.source, ctx.precision, ctx.battery, ctx.ancMode, ctx.wear))
        }

        guard !pending.isEmpty else { return }
        let coreAudio = hal.coreAudio
        let lastSummary = lastBatterySummaryRefreshAt
        // CoreAudio 音频活跃态查询与写盘统一收口到 BatteryCollectionCoordinator 串行队列，
        // 既不阻塞主线程 UI，也保证普通采样与断连边界、系统休眠/唤醒严格按 FIFO 顺序入库；
        // tsMs 在闭包内与 audioActivity 同刻读取，避免队列等待造成「旧时间戳 + 新音频态」错位。
        let snapshots = pending
        batteryCoordinator.enqueue(buildSamples: {
            let sampleTsMs = UInt64(Date().timeIntervalSince1970 * 1000.0)
            return snapshots.map { item in
                let activity = item.paired.connected
                    ? coreAudio.audioActivity(mac: item.paired.address)
                    : (outputRunning: false, inputRunning: false)
                return FfiBatterySampleInput(
                    mac: item.paired.address,
                    name: item.name,
                    brand: item.brand,
                    modelId: item.modelId,
                    formFactor: item.formFactor,
                    tsMs: sampleTsMs,
                    source: item.source,
                    precision: item.precision,
                    connected: item.paired.connected,
                    battery: item.battery,
                    audioActive: activity.outputRunning,
                    micActive: activity.inputRunning,
                    ancMode: item.ancMode,
                    wear: item.wear
                )
            }
        }, onWritten: { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.batteryDataRevision &+= 1
                let shouldRefresh = lastSummary.map { Date().timeIntervalSince($0) >= 60 } ?? true
                if shouldRefresh {
                    self.refreshBatterySummaries()
                }
            }
        })
    }

    /// 设备从已连接转为已断开时补写一条断连边界，确保 12 分钟内的短重连不会把两段会话粘连在一起
    private func recordBatteryDisconnectBoundary(for paired: FfiPairedDevice) {
        guard batteryCollectionEnabled, runtime != nil else { return }
        let norm = Self.normMac(paired.address)
        let adv = matchedNearby(for: paired)
        let binding = bindings.first(where: { Self.normMac($0.pairedAddress) == norm })
        let isApple = Self.isApplePaired(paired, binding: binding)
        let appleSpec = AppleProductSpec.resolve(paired: paired)
        let brand = adv?.brand ?? (isApple ? "apple" : (Self.isXiaomiPaired(paired, binding: binding) ? "xiaomi" : "unknown"))
        let modelId = appleSpec?.modelId ?? adv?.modelId ?? Self.parseModelId(fromDeviceId: binding?.deviceId)
        let ff: FfiFormFactor = isOverEar(for: paired, adv: adv, battery: nil) ? .overEarSingle : .twsWithCase
        let emptyBat = FfiBatteryInfo(
            left: nil,
            right: nil,
            caseBox: nil,
            single: nil,
            chargingLeft: false,
            chargingRight: false,
            chargingCase: false,
            chargingSingle: false
        )
        let sample = FfiBatterySampleInput(
            mac: paired.address,
            name: displayPairedName(paired),
            brand: brand,
            modelId: modelId,
            formFactor: ff,
            tsMs: UInt64(Date().timeIntervalSince1970 * 1000.0),
            source: isApple ? .nativeIops : .controlChannel,
            precision: .none,
            connected: false,
            battery: emptyBat,
            audioActive: false,
            micActive: false,
            ancMode: nil,
            wear: nil
        )
        batteryCoordinator.enqueue(samples: [sample]) { [weak self] in
            DispatchQueue.main.async {
                self?.batteryDataRevision &+= 1
            }
        }
    }

    func dismissActivePopup(deviceId: String) {
        popupController.dismiss(deviceId: deviceId)
        runtime?.dismissPopup(deviceId: deviceId, reason: .userClosed)
    }

    /// 结合系统已配对信息、原生控制状态与（若精确匹配到的）BLE 广播拼出预览数据：系统原生永远优先
    func previewState(for paired: FfiPairedDevice) -> FfiHeadphoneState {
        let adv = matchedNearby(for: paired)
        let norm = Self.normMac(paired.address)
        let native = nativeStates[norm]
        let appleSpec = AppleProductSpec.resolve(paired: paired)
        let binding = bindings.first(where: { Self.normMac($0.pairedAddress) == norm })
        let boundId = adv?.id ?? binding?.deviceId

        let brand: String
        if let advBrand = adv?.brand {
            brand = advBrand
        } else if Self.isApplePaired(paired, binding: binding) {
            brand = "apple"
        } else if Self.isXiaomiPaired(paired, binding: binding) {
            brand = "xiaomi"
        } else {
            brand = "unknown"
        }

        let modelId = appleSpec?.modelId ?? adv?.modelId ?? Self.parseModelId(fromDeviceId: binding?.deviceId)
        let battery = displayBattery(for: paired, adv: adv) ?? FfiBatteryInfo(
            left: nil,
            right: nil,
            caseBox: nil,
            single: nil,
            chargingLeft: false,
            chargingRight: false,
            chargingCase: false,
            chargingSingle: false
        )
        let wear = displayWear(for: paired, adv: adv)
        let overEar = isOverEar(for: paired, adv: adv, battery: battery)
        let currentNoise = effectiveNoiseControlState(
            deviceId: boundId,
            mac: paired.address,
            adv: adv,
            native: native
        )

        let supportedModes = ancModes(for: paired, adv: adv, native: native)
        let noiseCap: FfiNoiseControlCapability? = supportedModes.isEmpty
            ? nil
            : FfiNoiseControlCapability(modes: supportedModes.map { mode in
                ancModeCapability(for: paired, adv: adv, mode: mode)
            })

        let controlTransport: FfiTransportKind
        if let adv {
            controlTransport = adv.capabilities.controlTransport
        } else if brand == "apple" {
            controlTransport = .l2cap(psm: 0x1001)
        } else if Self.isXiaomiPaired(paired, binding: binding) {
            controlTransport = .rfcomm(serviceUuid: "0000fd2d-0000-1000-8000-00805f9b34fb", fallbackChannel: 24)
        } else {
            controlTransport = .none
        }

        let connection: FfiConnectionState
        if paired.connected {
            connection = .connected
        } else if let adv {
            connection = adv.connection
        } else {
            connection = .nearbyAdvertised
        }

        return FfiHeadphoneState(
            id: boundId ?? "paired:\(norm)",
            name: paired.name,
            brand: brand,
            modelId: modelId,
            connection: connection,
            rssi: adv?.rssi,
            lidOpen: adv?.lidOpen ?? true,
            battery: battery,
            wear: wear,
            noiseControl: currentNoise,
            toggles: adv?.toggles ?? [],
            capabilities: FfiDeviceCapabilities(
                formFactor: overEar ? .overEarSingle : .twsWithCase,
                hasLidEvent: adv?.capabilities.hasLidEvent ?? !overEar,
                hasWearDetection: (wear != nil) || (adv?.capabilities.hasWearDetection ?? false),
                noiseControl: noiseCap,
                toggles: adv?.capabilities.toggles ?? [],
                controlTransport: controlTransport
            ),
            animationPath: adv?.animationPath,
            lastSeenMs: adv?.lastSeenMs ?? 0,
            classicMac: paired.address,
            connectedHostTail: adv?.connectedHostTail
        )
    }

    /// 当前是否存在可供手动打开弹窗的真实耳机设备
    var canPreviewPopup: Bool {
        defaultPreviewCandidate() != nil
    }

    private func defaultPreviewCandidate() -> FfiHeadphoneState? {
        if let connectedPaired = sortedPairedDevices.first(where: \.connected) {
            return previewState(for: connectedPaired)
        }
        if let pairedWithAdv = sortedPairedDevices.first(where: { matchedNearby(for: $0) != nil }) {
            return previewState(for: pairedWithAdv)
        }
        if let nearby = sortedNearbyDevices.first {
            return nearby
        }
        if let anyPaired = sortedPairedDevices.first {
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
            let aOut = a.connected && isDefaultOutput(mac: a.address)
            let bOut = b.connected && isDefaultOutput(mac: b.address)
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

    nonisolated static func isApplePaired(_ paired: FfiPairedDevice, binding: FfiDeviceBinding? = nil) -> Bool {
        if paired.vendorId == 0x004C {
            return true
        }
        return binding?.deviceId.lowercased().hasPrefix("apple:") == true
    }

    /// 隔离 4 套非通用子方言机型（JLS18 / JieLi Anbei / OneMore Air2s / ZiMi 老款 / JieLi AI2000）
    nonisolated static func isXiaomiNonGenericDialect(vid: UInt16, pid: UInt16) -> Bool {
        switch (vid, pid) {
        case (0x2717, 0x34BC), (0x2717, 0x34BF),
             (0x2717, 0x501A), (0x2717, 0x501C), (0x2717, 0x5020),
             (0x5A4D, 0xAC01), (0x5A4D, 0xBA02...0xBA04), (0x5A4D, 0xEA01...0xEA03),
             (0x05D6, 0x2104):
            return true
        default:
            return false
        }
    }

    nonisolated static func isXiaomiStandardRcsp(vid: UInt16, pid: UInt16) -> Bool {
        (vid == 0x2717 && !isXiaomiNonGenericDialect(vid: vid, pid: pid))
            || (vid == 0x5A4D && (0xEA0E...0xEA10).contains(pid))
    }

    /// 严格按绑定指纹、标准 RCSP VID/PID 与缓存 SDP UUID 判定小米设备（严禁依赖设备 name）
    nonisolated static func isXiaomiPaired(_ paired: FfiPairedDevice, binding: FfiDeviceBinding? = nil) -> Bool {
        if let devId = binding?.deviceId.lowercased(), devId.hasPrefix("xiaomi:") {
            let parts = devId.split(separator: ":")
            if parts.count >= 3,
               let vid = UInt16(parts[1], radix: 16),
               let pid = UInt16(parts[2], radix: 16) {
                return isXiaomiStandardRcsp(vid: vid, pid: pid)
            }
            return true
        }
        if let vid = paired.vendorId, let pid = paired.productId {
            if isXiaomiNonGenericDialect(vid: vid, pid: pid) {
                return false
            }
            if isXiaomiStandardRcsp(vid: vid, pid: pid) {
                return true
            }
        }
        return paired.sdpUuids.contains { u in
            let low = u.lowercased()
            return low.contains("0000fd2d-")
                || low == "0xfd2d"
                || low.contains("00001101-0000-1000-8000-008584d01810")
                || low.contains("df21fe2c")
        }
    }

    nonisolated static func parseModelId(fromDeviceId deviceId: String?) -> String? {
        guard let devId = deviceId?.lowercased() else { return nil }
        let parts = devId.split(separator: ":")
        if parts.first == "apple", parts.count >= 2, let m = UInt16(parts[1], radix: 16) {
            return String(format: "0x%04X", m)
        }
        if parts.first == "xiaomi", parts.count >= 3, let pid = UInt16(parts[2], radix: 16) {
            return String(format: "0x%04X", pid)
        }
        return nil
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
        // 严禁按名称匹配附近广播
        return false
    }

    /// 设备卡片、菜单栏徽章与已连接弹窗展示的电量。
    /// 统一交由 BatteryFusionPolicy 生成展示投影，与入库层保持同一套权威充电位与入耳互斥不变量。
    func displayBattery(for paired: FfiPairedDevice, adv: FfiHeadphoneState?) -> FfiBatteryInfo? {
        fuseBattery(for: paired, adv: adv)?.displayBattery.toFfi()
    }

    /// 已连接设备的佩戴状态（系统原生永远优先于 BLE 广播，未连接时不展示）
    func displayWear(for paired: FfiPairedDevice, adv: FfiHeadphoneState?) -> FfiWearState? {
        guard paired.connected else { return nil }
        return nativeStates[Self.normMac(paired.address)]?.wear ?? adv?.wear
    }

    /// 解析已配对设备支持的降噪模式（严禁依赖设备 name）：
    /// Apple 已知 productId -> 广播能力 -> Apple 原生 'lstm' -> 小米绑定/SDP/VID-PID
    /// 注意：只有 Apple 将自适应作为第 4 个顶层模式；小米的自适应属于「降噪」模式内的档位/子开关。
    func ancModes(for paired: FfiPairedDevice, adv: FfiHeadphoneState?, native: FfiStatePatch?) -> [FfiAncMode] {
        if let specModes = AppleProductSpec.resolve(paired: paired)?.ancModes {
            if specModes.isEmpty {
                return []
            }
            var modes = specModes
            if native?.noiseControl?.mode == .adaptive && !modes.contains(.adaptive) {
                modes.append(.adaptive)
            }
            return modes
        }
        let norm = Self.normMac(paired.address)
        let binding = bindings.first(where: { Self.normMac($0.pairedAddress) == norm })
        if let caps = adv?.capabilities.noiseControl {
            var modes = caps.modes.map(\.mode)
            if Self.isApplePaired(paired, binding: binding),
               native?.noiseControl?.mode == .adaptive,
               !modes.contains(.adaptive) {
                modes.append(.adaptive)
            }
            return modes
        }
        if paired.connected, Self.isApplePaired(paired, binding: binding), native?.noiseControl != nil {
            if native?.noiseControl?.mode == .adaptive {
                return [.off, .noiseCancellation, .transparency, .adaptive]
            }
            return [.off, .noiseCancellation, .transparency]
        }
        if Self.isXiaomiPaired(paired, binding: binding) {
            return [.off, .noiseCancellation, .transparency]
        }
        return []
    }

    /// 获取指定模式的能力定义（保留档位列表与子开关；小米离线或暂无广播时兜底与 Rust 驱动一致）
    func ancModeCapability(for paired: FfiPairedDevice, adv: FfiHeadphoneState?, mode: FfiAncMode) -> FfiModeCapability {
        if let matched = adv?.capabilities.noiseControl?.modes.first(where: { $0.mode == mode }) {
            return matched
        }
        let norm = Self.normMac(paired.address)
        let binding = bindings.first(where: { Self.normMac($0.pairedAddress) == norm })
        if mode == .noiseCancellation, Self.isXiaomiPaired(paired, binding: binding) {
            return FfiModeCapability(
                mode: .noiseCancellation,
                level: .discrete(labels: ["balanced", "mild", "deep"]),
                subToggles: ["auto_noise"]
            )
        }
        return FfiModeCapability(mode: mode, level: nil, subToggles: [])
    }

    /// 判断已配对设备是否为头戴式（仅依据 Apple productId、广播形态与单电量特征，严禁依赖设备 name）
    func isOverEar(for paired: FfiPairedDevice, adv: FfiHeadphoneState?, battery: FfiBatteryInfo?) -> Bool {
        if let spec = AppleProductSpec.resolve(paired: paired) {
            return spec.formFactor == .overEarSingle
        }
        if let form = adv?.capabilities.formFactor {
            return form == .overEarSingle
        }
        if let battery, battery.single != nil, battery.left == nil, battery.right == nil {
            return true
        }
        return false
    }

    /// 附近广播按 RSSI 从强到弱排序
    var sortedNearbyDevices: [FfiHeadphoneState] {
        nearbyDevices.sorted { ($0.rssi ?? -127) > ($1.rssi ?? -127) }
    }

    /// 把已配对设备和附近广播里的同一台设备精确对上：仅认 classicMac 与 bindings
    func matchedNearby(for paired: FfiPairedDevice) -> FfiHeadphoneState? {
        let wantMac = Self.normMac(paired.address)
        if let byMac = nearbyDevices.first(where: {
            $0.classicMac.map(Self.normMac) == wantMac
        }) {
            return byMac
        }
        if let binding = bindings.first(where: {
            Self.normMac($0.pairedAddress) == wantMac
        }), let byBind = nearbyDevices.first(where: { $0.id == binding.deviceId }) {
            return byBind
        }
        return nil
    }

    /// 反向把附近广播设备精确关联到系统已配对设备：仅认 classicMac 与 bindings
    func matchedPaired(for nearby: FfiHeadphoneState) -> FfiPairedDevice? {
        if let mac = nearby.classicMac.map(Self.normMac) {
            if let byMac = pairedDevices.first(where: {
                Self.normMac($0.address) == mac
            }) {
                return byMac
            }
        }
        if let binding = bindings.first(where: { $0.deviceId == nearby.id }) {
            let bindMac = Self.normMac(binding.pairedAddress)
            if let byBind = pairedDevices.first(where: {
                Self.normMac($0.address) == bindMac
            }) {
                return byBind
            }
        }
        return nil
    }

    private func handleEngineEvent(_ event: FfiEngineEvent) {
        switch event {
        case .popupTriggered(let device):
            upsertDevice(device)
            // 办公室防误弹：Apple 与 Xiaomi 广播均只对精确匹配到本机已配对设备的耳机自动弹窗
            let matched = matchedPaired(for: device)
            let label = matched.map { displayPairedName($0) } ?? displayName(for: device)
            let brandLow = device.brand.lowercased()
            if (brandLow == "apple" || brandLow == "xiaomi") && matched == nil {
                runtime?.dismissPopup(deviceId: device.id, reason: .userClosed)
                LidPopLogger.debug("APP", "拦截未绑定 \(device.brand) 广播自动弹窗: \(label) (\(device.id))")
                return
            }
            if ignoredDeviceIds.contains(device.id) {
                runtime?.dismissPopup(deviceId: device.id, reason: .userClosed)
                appendLog(L10n.f("log.ignored_popup_skipped", label))
                return
            }
            if quietDuringPresentation && PresentationGuard.isScreenCaptured() {
                runtime?.dismissPopup(deviceId: device.id, reason: .userClosed)
                appendLog(L10n.f("log.presentation_quiet", label))
                return
            }
            if let matched, popupController.isShowing(deviceId: device.id, mac: Self.normMac(matched.address)) {
                LidPopLogger.debug("APP", "已有同设备弹窗在展示，跳过重复开盖弹出: \(label)")
                return
            }
            let dismissSecs = Int(runtime?.getConfig().proximity.popupAutoDismissSecs ?? 6)
            LidPopLogger.debug("APP", "弹窗触发详情 id=\(device.id) conn=\(device.connection) rssi=\(device.rssi.map(String.init) ?? "-") lidOpen=\(device.lidOpen.map(String.init) ?? "-") battery=\(device.battery) anc=\(device.noiseControl.map { "\($0.mode)" } ?? "-") 自动收起=\(dismissSecs)s")
            popupController.show(device: device, state: self, autoDismissSecs: dismissSecs)
            appendLog(kind: .popupTriggered, L10n.f("log.popup_triggered", label, device.rssi.map { "\($0) dBm" } ?? "-"))

            // 已连接设备弹窗若尚未拿到当前降噪模式，静默补拉一次
            if device.connection == .connected,
               let target = matchedPaired(for: device)?.address ?? device.classicMac,
               effectiveNoiseMode(deviceId: device.id, mac: target, adv: device, native: nativeStates[Self.normMac(target)]) == nil,
               let rt = self.runtime {
                let norm = Self.normMac(target)
                let appleControl = self.hal.appleControl
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    if let patch = rt.refreshNativeState(deviceIdOrAddress: target) {
                        let meta = (patch.battery != nil) ? appleControl.lastBatteryMeta(address: target) : nil
                        DispatchQueue.main.async {
                            self?.nativeStates[norm] = patch
                            if let meta {
                                self?.nativeBatteryMeta[norm] = meta
                            } else {
                                self?.nativeBatteryMeta.removeValue(forKey: norm)
                            }
                            if let mode = patch.noiseControl?.mode {
                                self?.confirmedNoiseModes[norm] = mode
                            }
                        }
                    }
                }
            }
        case .deviceUpdated(let device):
            let previousDevice = nearbyDevices.first(where: { $0.id == device.id })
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
            if device.noiseControl != nil {
                popupController.refreshHeightIfVisible()
            }
            if let paired = matchedPaired(for: device) {
                let stateChanged = previousDevice == nil
                    || previousDevice?.battery != device.battery
                    || previousDevice?.wear != device.wear
                    || previousDevice?.noiseControl?.mode != device.noiseControl?.mode
                let macKey = Self.normMac(paired.address)
                let now = Date()
                let throttled = !stateChanged
                    && lastBleBatteryCaptureAt[macKey].map { now.timeIntervalSince($0) < 5.0 } == true
                if !throttled {
                    lastBleBatteryCaptureAt[macKey] = now
                    captureBatterySamples()
                }
            }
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
            let label = paired.map { displayPairedName($0) } ?? adv.map { displayName(for: $0) } ?? address
            appendLog(L10n.f("log.noise_synced", label, mode.displayTitle))
            captureBatterySamples()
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
        if patch.battery != nil {
            let paired = pairedDevices.first(where: { Self.normMac($0.address) == norm })
            let binding = bindings.first(where: { Self.normMac($0.pairedAddress) == norm })
            let chargingAuthoritative = paired.map { !Self.isApplePaired($0, binding: binding) } ?? false
            nativeBatteryMeta[norm] = AppleNativeControlBridge.NativeBatteryMeta(
                source: .controlChannel,
                chargingAuthoritative: chargingAuthoritative
            )
        }

        guard let actualMode = patch.noiseControl?.mode else {
            if patch.battery != nil || patch.wear != nil {
                captureBatterySamples()
            }
            return
        }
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
            let label = paired.map { displayPairedName($0) } ?? adv.map { displayName(for: $0) } ?? address
            appendLog(L10n.f("log.noise_synced", label, actualMode.displayTitle))
        }
        captureBatterySamples()
        popupController.refreshHeightIfVisible()
    }

    private func upsertDevice(_ device: FfiHeadphoneState) {
        let label = displayName(for: device)
        if let idx = nearbyDevices.firstIndex(where: { $0.id == device.id }) {
            let old = nearbyDevices[idx]
            nearbyDevices[idx] = device
            if old.connection != .connected && device.connection == .connected {
                refreshPaired()
            }
            if old.classicMac != device.classicMac {
                autoBindXiaomiIfMatched(device)
            }
            if old.battery != device.battery {
                LidPopLogger.debug("BLE", "电量更新: \(label) left=\(device.battery.left.map(String.init) ?? "-") right=\(device.battery.right.map(String.init) ?? "-") case=\(device.battery.caseBox.map(String.init) ?? "-") single=\(device.battery.single.map(String.init) ?? "-")")
            }
            if old.noiseControl?.mode != device.noiseControl?.mode, let mode = device.noiseControl?.mode {
                appendLog(L10n.f("log.noise_synced", label, mode.displayTitle))
            }
        } else {
            nearbyDevices.append(device)
            autoBindXiaomiIfMatched(device)
            if device.connection == .connected {
                refreshPaired()
            }
            LidPopLogger.debug("BLE", "发现设备: \(label) id=\(device.id) rssi=\(device.rssi.map(String.init) ?? "-") mac=\(device.classicMac ?? "-")")
        }
    }

    /// 收到带 classicMac 的小米广播时立即同步持久化绑定，解锁开盖直弹与离线品牌/型号还原
    private func autoBindXiaomiIfMatched(_ device: FfiHeadphoneState) {
        guard device.brand.lowercased() == "xiaomi",
              let mac = device.classicMac.map(Self.normMac),
              let paired = pairedDevices.first(where: { Self.normMac($0.address) == mac }),
              let rt = self.runtime else {
            return
        }
        let alreadyBound = bindings.contains {
            $0.deviceId == device.id && Self.normMac($0.pairedAddress) == mac
        }
        guard !alreadyBound else { return }
        for stale in bindings where Self.normMac(stale.pairedAddress) == mac && stale.deviceId != device.id && stale.deviceId.hasPrefix("xiaomi:") {
            try? rt.unbindDevice(deviceId: stale.deviceId)
        }
        bindDevice(deviceId: device.id, pairedAddress: paired.address, pairedName: paired.name)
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
