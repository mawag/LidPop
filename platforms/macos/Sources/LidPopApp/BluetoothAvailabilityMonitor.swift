import AppKit
import CoreBluetooth

/// 系统蓝牙对 LidPop 是否可用。
/// Rust 侧 btleplug 的 `CentralState` 只有开 / 关 / 未知三态，分不出「没授权」，
/// 所以这里直接问 CoreBluetooth，专门给菜单栏做状态提示和跳转引导。
enum BluetoothAvailability: Equatable {
    /// 启动中，或系统正在重置蓝牙
    case unknown
    case ready
    case poweredOff
    case unauthorized
    /// 系统设置里已经允许了，但本进程拿到的仍是旧的未授权状态，要重启才生效
    case relaunchRequired
    /// bluetoothd 重启后经典蓝牙会话卡死在 unsupported，无法静默重启或冷却期内仍异常时的兜底提示
    case classicSessionResetRequired
    case unsupported

    /// 需要用户处理的状态（扫描肯定收不到广播，或经典蓝牙会话异常需要重启恢复）
    var needsAttention: Bool {
        switch self {
        case .poweredOff, .unauthorized, .relaunchRequired, .classicSessionResetRequired, .unsupported:
            return true
        case .unknown, .ready:
            return false
        }
    }

    var title: String {
        switch self {
        case .poweredOff: return L10n.t("bluetooth.off.title")
        case .unauthorized: return L10n.t("bluetooth.unauthorized.title")
        case .relaunchRequired: return L10n.t("bluetooth.relaunch.title")
        case .classicSessionResetRequired: return L10n.t("bluetooth.classic_reset.title")
        case .unsupported: return L10n.t("bluetooth.unsupported.title")
        case .unknown, .ready: return ""
        }
    }

    var subtitle: String {
        switch self {
        case .poweredOff: return L10n.t("bluetooth.off.subtitle")
        case .unauthorized: return L10n.t("bluetooth.unauthorized.subtitle")
        case .relaunchRequired: return L10n.t("bluetooth.relaunch.subtitle")
        case .classicSessionResetRequired: return L10n.t("bluetooth.classic_reset.subtitle")
        case .unsupported: return L10n.t("bluetooth.unsupported.subtitle")
        case .unknown, .ready: return ""
        }
    }

    /// 跳转系统设置的候选地址，按顺序尝试；不支持的硬件没有可跳的地方
    var settingsURLs: [URL] {
        let raw: [String]
        switch self {
        case .poweredOff:
            raw = [
                "x-apple.systempreferences:com.apple.BluetoothSettings",
                "x-apple.systempreferences:com.apple.preferences.Bluetooth"
            ]
        case .unauthorized:
            raw = ["x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth"]
        case .relaunchRequired, .classicSessionResetRequired, .unsupported, .unknown, .ready:
            raw = []
        }
        return raw.compactMap(URL.init(string:))
    }
}

/// 只读监听系统蓝牙开关与授权状态，不扫描、不连接
final class BluetoothAvailabilityMonitor: NSObject, CBCentralManagerDelegate {
    private var central: CBCentralManager?
    private var onChange: ((BluetoothAvailability) -> Void)?

    /// 回调在主队列上触发
    func start(onChange: @escaping (BluetoothAvailability) -> Void) {
        guard central == nil else { return }
        self.onChange = onChange
        // 关掉系统自带的「打开蓝牙」弹框，改由菜单栏自己提示
        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionShowPowerAlertKey: false]
        )
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        onChange?(Self.map(central.state))
    }

    static func map(_ state: CBManagerState) -> BluetoothAvailability {
        switch state {
        case .poweredOn: return .ready
        case .poweredOff: return .poweredOff
        case .unauthorized: return .unauthorized
        case .unsupported: return .unsupported
        case .resetting, .unknown: return .unknown
        @unknown default: return .unknown
        }
    }

    // MARK: - 子进程授权探针

    /// 探针子进程的启动参数
    static let probeArgument = "--probe-bluetooth-authorization"

    /// 在 App 初始化最前面调用：带探针参数启动时只打印当前授权值并退出，不进入界面。
    /// 系统设置里补开权限后，本进程里的 `CBManager.authorization` 和 CoreBluetooth 状态不会跟着变
    /// （2026-12-17 实测：授权后面板一直停在未授权），新进程才能读到最新值。
    /// 探针就是同一个 .app 里的同一个可执行文件，TCC 认的是同一个身份。
    static func runProbeIfRequested() {
        guard CommandLine.arguments.contains(probeArgument) else { return }
        print(CBManager.authorization.rawValue)
        exit(0)
    }

    /// 拉起自己的可执行文件当探针，读系统里最新的蓝牙授权；回调在后台队列，失败时为 nil
    static func probeAuthorizationInFreshProcess(completion: @escaping (CBManagerAuthorization?) -> Void) {
        guard let executableURL = Bundle.main.executableURL else {
            completion(nil)
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let task = Process()
            task.executableURL = executableURL
            task.arguments = [probeArgument]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            do {
                try task.run()
            } catch {
                completion(nil)
                return
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            completion(Int(text).flatMap { CBManagerAuthorization(rawValue: $0) })
        }
    }

    /// 打开对应的系统设置页，成功返回 true
    @discardableResult
    static func openSettings(for availability: BluetoothAvailability) -> Bool {
        for url in availability.settingsURLs where NSWorkspace.shared.open(url) {
            return true
        }
        return false
    }
}
