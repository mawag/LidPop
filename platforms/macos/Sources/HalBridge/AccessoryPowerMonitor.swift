import Foundation
import IOKit.ps
import notify

/// 系统外设电源（powerd）报告的已连接 Apple 耳机标识，用于 0 秒精确获取其 CoreBluetooth UUID
public struct AppleAccessoryIdentity: Sendable, Equatable {
    public let vendorId: UInt16
    public let productId: UInt16
    public let accessoryUuid: String
    public let name: String
}

/// 系统外设电源（powerd / IOPS）报告的 Apple 耳机实时电量与充电位快照
public struct AppleIopsBatterySnapshot: Sendable, Equatable {
    public let productId: UInt16
    public let accessoryUuid: String
    public var left: UInt8?
    public var right: UInt8?
    public var caseBox: UInt8?
    public var single: UInt8?
    public var chargingLeft: Bool
    public var chargingRight: Bool
    public var chargingCase: Bool
    public var chargingSingle: Bool
}

/// 监听系统外设电源 Darwin 通知，在蓝牙配件电量或充电状态变更时主动触发刷新。
public final class AccessoryPowerMonitor: @unchecked Sendable {
    private typealias CopyPowerSourcesByTypeFn = @convention(c) (Int32) -> Unmanaged<CFTypeRef>?

    private static let copyPowerSourcesByType: CopyPowerSourcesByTypeFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let sym = dlsym(handle, "IOPSCopyPowerSourcesByType") else {
            return nil
        }
        return unsafeBitCast(sym, to: CopyPowerSourcesByTypeFn.self)
    }()

    /// 读取系统外设电源（powerd / kIOPSSourceForAccessories）里已连接的 Apple/Beats 耳机及其精确 UUID
    public static func readConnectedAppleAccessories() -> [AppleAccessoryIdentity] {
        guard let fn = copyPowerSourcesByType,
              let snap = fn(4)?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snap)?.takeRetainedValue() as? [CFTypeRef] else {
            return []
        }

        var orderedKeys: [String] = []
        var byKey: [String: (ident: AppleAccessoryIdentity, isCasePart: Bool)] = [:]
        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(snap, ps)?.takeUnretainedValue() as? [String: Any],
                  let vid = (desc["Vendor ID"] as? NSNumber)?.uint16Value, vid == 0x004C,
                  let pid = (desc["Product ID"] as? NSNumber)?.uint16Value, (pid >> 8) == 0x20,
                  let rawId = (desc["Accessory Identifier"] as? String) ?? (desc["Group Identifier"] as? String),
                  let uuid = UUID(uuidString: rawId) else {
                continue
            }
            let normUuid = uuid.uuidString.lowercased()
            let dedupKey = "\(pid):\(normUuid)"
            let isCasePart = (desc["Part Identifier"] as? String)?
                .caseInsensitiveCompare("Case") == .orderedSame
            let name = (desc["Name"] as? String) ?? ""
            let ident = AppleAccessoryIdentity(
                vendorId: vid,
                productId: pid,
                accessoryUuid: normUuid,
                name: name
            )
            if let existing = byKey[dedupKey] {
                // 同一副耳机在 IOPS 会分别上报主体与 Case，优先保留主体条目（避免带上「充电盒」后缀）
                if existing.isCasePart && !isCasePart {
                    byKey[dedupKey] = (ident, isCasePart)
                }
                continue
            }
            orderedKeys.append(dedupKey)
            byKey[dedupKey] = (ident, isCasePart)
        }
        return orderedKeys.compactMap { byKey[$0]?.ident }
    }

    /// 读取系统外设电源（powerd / kIOPSSourceForAccessories）中 Apple/Beats 耳机的原生电量与充电状态
    public static func readConnectedAppleBatteries() -> [AppleIopsBatterySnapshot] {
        guard let fn = copyPowerSourcesByType,
              let snap = fn(4)?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snap)?.takeRetainedValue() as? [CFTypeRef] else {
            return []
        }

        var orderedKeys: [String] = []
        var byKey: [String: AppleIopsBatterySnapshot] = [:]

        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(snap, ps)?.takeUnretainedValue() as? [String: Any],
                  let vid = (desc["Vendor ID"] as? NSNumber)?.uint16Value, vid == 0x004C,
                  let pid = (desc["Product ID"] as? NSNumber)?.uint16Value, (pid >> 8) == 0x20,
                  let rawId = (desc["Accessory Identifier"] as? String) ?? (desc["Group Identifier"] as? String),
                  let uuid = UUID(uuidString: rawId) else {
                continue
            }

            let normUuid = uuid.uuidString.lowercased()
            let dedupKey = "\(pid):\(normUuid)"
            var entry = byKey[dedupKey] ?? AppleIopsBatterySnapshot(
                productId: pid,
                accessoryUuid: normUuid,
                left: nil,
                right: nil,
                caseBox: nil,
                single: nil,
                chargingLeft: false,
                chargingRight: false,
                chargingCase: false,
                chargingSingle: false
            )

            let isCharging = (desc["Is Charging"] as? Bool)
                ?? ((desc["Is Charging"] as? NSNumber)?.boolValue ?? false)
            let rawCapacity = (desc["Current Capacity"] as? NSNumber)?.intValue
            let validPct: UInt8? = rawCapacity.flatMap { cap in
                if (1...100).contains(cap) || (cap == 0 && isCharging) {
                    return UInt8(cap)
                }
                return nil
            }
            let part = (desc["Part Identifier"] as? String)?.lowercased() ?? ""

            switch part {
            case "left":
                if let validPct { entry.left = validPct }
                entry.chargingLeft = isCharging
            case "right":
                if let validPct { entry.right = validPct }
                entry.chargingRight = isCharging
            case "case":
                if let validPct { entry.caseBox = validPct }
                entry.chargingCase = isCharging
            default:
                if let validPct { entry.single = validPct }
                entry.chargingSingle = isCharging
            }

            if byKey[dedupKey] == nil {
                orderedKeys.append(dedupKey)
            }
            byKey[dedupKey] = entry
        }

        return orderedKeys.compactMap { byKey[$0] }
    }

    private static let notificationKeys = [
        "com.apple.system.accpowersources.source",
        "com.apple.system.accpowersources.attach",
        "com.apple.system.accpowersources.timeremaining",
    ]

    private let queue = DispatchQueue(label: "lidpop.acc-power-monitor", qos: .utility)
    private var tokens: [Int32] = []
    private var pendingWork: DispatchWorkItem?
    private var debounceInterval: TimeInterval = 0.5
    private var onChange: (@Sendable () -> Void)?

    public init() {}

    deinit {
        stop()
    }

    /// 开始监听系统外设电源通知（默认 0.5 秒防抖合并左右耳同时上报的多次事件）
    public func start(debounce: TimeInterval = 0.5, onChange: @escaping @Sendable () -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.debounceInterval = debounce
            self.onChange = onChange
            guard self.tokens.isEmpty else { return }

            for key in Self.notificationKeys {
                var token: Int32 = 0
                let status = notify_register_dispatch(key, &token, self.queue) { [weak self] _ in
                    self?.scheduleDebouncedNotifyLocked()
                }
                if status == NOTIFY_STATUS_OK {
                    self.tokens.append(token)
                } else {
                    LidPopLogger.error("POWER", "注册外设电源通知失败 key=\(key) status=\(status)")
                }
            }
            LidPopLogger.debug("POWER", "外设电源通知监听已启动，注册 \(self.tokens.count)/\(Self.notificationKeys.count) 路，防抖 \(debounce)s")
        }
    }

    /// 停止监听并同步注销所有 Darwin 通知 token
    public func stop() {
        queue.sync {
            pendingWork?.cancel()
            pendingWork = nil
            for token in tokens {
                notify_cancel(token)
            }
            tokens.removeAll()
            onChange = nil
        }
    }

    private func scheduleDebouncedNotifyLocked() {
        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingWork = nil
            LidPopLogger.debug("POWER", "收到系统外设电源通知，触发原生状态刷新")
            self.onChange?()
        }
        pendingWork = work
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }
}
