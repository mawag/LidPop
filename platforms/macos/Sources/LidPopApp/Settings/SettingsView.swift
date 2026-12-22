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
        let view = SettingsView(state: state, onClose: { [weak self] in
            self?.window?.close()
        })
        let host = NSHostingController(rootView: view)
        let w = NSWindow(contentViewController: host)
        w.title = L10n.t("settings.window.title")
        w.styleMask = [.titled, .closable, .miniaturizable]
        w.center()
        w.isReleasedWhenClosed = false
        self.window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 切换应用语言后即时更新已打开设置窗口的标题栏
    func updateLocalizedTitle() {
        window?.title = L10n.t("settings.window.title")
    }

    /// 设置窗口当前是否可见，用于避免后台静默重启打断用户编辑
    var isVisible: Bool {
        window?.isVisible == true
    }
}

/// 底部提示栏语义状态（取代依赖中文关键字“失败”判断红色）
private enum SaveBanner: Equatable {
    case idle
    case restoredDefaults
    case launchAtLoginFailed(String)
    case saveFailedInvalidMac

    var isError: Bool {
        switch self {
        case .launchAtLoginFailed, .saveFailedInvalidMac:
            return true
        case .idle, .restoredDefaults:
            return false
        }
    }

    var text: String {
        switch self {
        case .idle:
            return L10n.t("settings.footer.default_hint")
        case .restoredDefaults:
            return L10n.t("settings.footer.restored_defaults")
        case .launchAtLoginFailed(let msg):
            return L10n.f("settings.footer.launch_login_failed", msg)
        case .saveFailedInvalidMac:
            return L10n.t("settings.footer.save_failed_mac")
        }
    }
}

struct SettingsView: View {
    @ObservedObject var state: AppState
    /// 保存成功后关闭设置窗口，由窗口控制器传入
    let onClose: () -> Void

    @State private var fastRssi: Int = -46
    @State private var normalRssi: Int = -56
    @State private var windowPackets: Int = 3
    @State private var windowMaxMs: Int = 2500
    @State private var dismissSecs: Int = 6
    @State private var cooldownSecs: Int = 25
    @State private var absenceSecs: Int = 7
    @State private var hostMac: String = ""
    @State private var saveBanner: SaveBanner = .idle

    @State private var screenMode: PopupScreenMode = PopupScreenMode.current

    @State private var selectedNearbyId: String = ""
    @State private var selectedPairedAddr: String = ""

    var body: some View {
        let _ = state.appLanguage
        VStack(alignment: .leading, spacing: 14) {
            // 上半区：实时附近信号监测（分区可视化）
            SignalMonitorCard(state: state, fastRssi: fastRssi, normalRssi: normalRssi)

            // 下半区：双栏卡片化参数布局（使左右两张卡片等高对齐）
            HStack(alignment: .top, spacing: 14) {
                ThresholdPolicyCard(
                    fastRssi: $fastRssi,
                    normalRssi: $normalRssi,
                    windowPackets: $windowPackets,
                    windowMaxMs: $windowMaxMs
                )
                RhythmAndDisplayCard(
                    dismissSecs: $dismissSecs,
                    cooldownSecs: $cooldownSecs,
                    absenceSecs: $absenceSecs,
                    screenMode: $screenMode,
                    hostMac: $hostMac
                )
            }
            .fixedSize(horizontal: false, vertical: true)
            // L10n 读的是静态变量，SwiftUI 感知不到语言变化：只持有 @Binding 的子卡片会被跳过重算，
            // macOS 下拉框在选中值不变时也不刷新标题。切语言时整块重建，草稿参数存在本视图的 @State 里不受影响。
            // 别把 id 挪到最外层，那里的 onAppear 会重新 loadFromRuntime，覆盖未保存的修改。
            .id(state.appLanguage)

            // 轻量偏好与管理入口行，理由同上
            SettingsPreferencesStrip(state: state)
                .id(state.appLanguage)

            Spacer(minLength: 0)

            // 底部常驻操作栏
            HStack(spacing: 12) {
                LaunchAtLoginToggle(state: state) { message in
                    saveBanner = message.map { .launchAtLoginFailed($0) } ?? .idle
                }

                Text(saveBanner.text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(saveBanner.isError ? LidPopPalette.batteryRed : .secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button(L10n.t("settings.footer.restore_defaults")) {
                    fastRssi = -46
                    normalRssi = -56
                    windowPackets = 3
                    windowMaxMs = 2500
                    dismissSecs = 6
                    cooldownSecs = 25
                    absenceSecs = 7
                    saveBanner = .restoredDefaults
                }
                .controlSize(.regular)
                .fixedSize()

                Button(L10n.t("common.save")) {
                    // 失败时留在窗口里，让底部红字提示能被看到
                    if saveToRuntime() {
                        onClose()
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .fixedSize()
            }
            .modifier(FocusRingHiddenModifier())
        }
        .padding(18)
        // 高度交给内容决定，增删一行设置项窗口会跟着变，不会留空白
        .frame(width: 720)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            state.refreshLaunchAtLogin()
            loadFromRuntime()
            screenMode = PopupScreenMode.current
            state.refreshBindings()
            applyPreselectedNearby()
        }
        .onChange(of: state.preselectedNearbyIdForBinding) { _ in
            applyPreselectedNearby()
        }
        .sheet(isPresented: $state.showDeviceManagerSheet) {
            DeviceManagerSheet(
                state: state,
                selectedNearbyId: $selectedNearbyId,
                selectedPairedAddr: $selectedPairedAddr
            )
        }
    }

    // MARK: - 辅助逻辑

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

    /// 保存并热更新到近场引擎。成功返回 true，失败返回 false 并在底部提示里写明原因。
    private func saveToRuntime() -> Bool {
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
            emitDiagnosticPackets: false,
            batteryCollectionEnabled: state.batteryCollectionEnabled
        )
        guard state.saveConfig(cfg) else {
            saveBanner = .saveFailedInvalidMac
            return false
        }
        // 成功后窗口会关掉，清空提示，免得下次打开还挂着上一次的状态
        saveBanner = .idle
        return true
    }
}
