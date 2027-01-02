import Foundation
#if canImport(LidPopFFI)
import LidPopFFI
#endif

/// 零依赖纯 Swift 电量快照（用于策略核心与脱离 FFI 的独立单元测试）
public struct BatterySnapshot: Equatable, Sendable {
    public var left: UInt8?
    public var right: UInt8?
    public var caseBox: UInt8?
    public var single: UInt8?
    public var chargingLeft: Bool
    public var chargingRight: Bool
    public var chargingCase: Bool
    public var chargingSingle: Bool

    public init(
        left: UInt8? = nil,
        right: UInt8? = nil,
        caseBox: UInt8? = nil,
        single: UInt8? = nil,
        chargingLeft: Bool = false,
        chargingRight: Bool = false,
        chargingCase: Bool = false,
        chargingSingle: Bool = false
    ) {
        self.left = left
        self.right = right
        self.caseBox = caseBox
        self.single = single
        self.chargingLeft = chargingLeft
        self.chargingRight = chargingRight
        self.chargingCase = chargingCase
        self.chargingSingle = chargingSingle
    }

    public var hasAnyValue: Bool {
        left != nil || right != nil || caseBox != nil || single != nil
    }
}

/// 佩戴状态快照（纯 Swift 值类型）
public struct BatteryWearSnapshot: Equatable, Sendable {
    public var leftInEar: Bool?
    public var rightInEar: Bool?

    public init(leftInEar: Bool? = nil, rightInEar: Bool? = nil) {
        self.leftInEar = leftInEar
        self.rightInEar = rightInEar
    }
}

/// 观测来源（与 FfiBatterySource 语义一一对应）
public enum BatteryObservationSource: Equatable, Sendable {
    case nativeIops
    case nativeIobt
    case controlChannel
    case bleAdv
}

/// 观测精度（与 FfiBatteryPrecision 语义一一对应）
public enum BatteryObservationPrecision: Equatable, Sendable {
    case exact1Pct
    case coarse10Pct
    case none
}

/// 设备电池融合能力声明：门控精度、控制通道充电位与佩戴/充电物理互斥规则
public struct BatteryCapabilities: Equatable, Sendable {
    public let blePrecision: BatteryObservationPrecision
    public let hasControlChargingBits: Bool
    /// 入耳式 TWS 为 false（在耳时物理不可能在盒充电）；支持边戴边有线充电的头戴式为 true
    public let supportsChargingWhileWorn: Bool

    public init(
        blePrecision: BatteryObservationPrecision,
        hasControlChargingBits: Bool,
        supportsChargingWhileWorn: Bool = false
    ) {
        self.blePrecision = blePrecision
        self.hasControlChargingBits = hasControlChargingBits
        self.supportsChargingWhileWorn = supportsChargingWhileWorn
    }
}

/// 辅助源（如 BLE 广播）三档新鲜度模型：
/// - `fresh`（<= 15s）：可借用瞬态充电位与展示兜底；
/// - `retainedStale`（15s–300s）：禁止借用瞬态充电位，仅允许展示投影保留末次有效电量/充电盒电量；
/// - `expired`（> 300s 或无观测时间）：视为未知，不参与任何兜底。
public enum AuxiliaryFreshness: Equatable, Sendable {
    public static let freshWindowMs: UInt64 = 15_000
    public static let retainedStaleWindowMs: UInt64 = 300_000

    case fresh
    case retainedStale
    case expired

    public static func evaluate(observedAtMs: UInt64?, nowMs: UInt64) -> AuxiliaryFreshness {
        guard let observedAtMs, observedAtMs > 0 else {
            return .expired
        }
        let ageMs = nowMs >= observedAtMs ? (nowMs - observedAtMs) : 0
        if ageMs <= freshWindowMs {
            return .fresh
        }
        if ageMs <= retainedStaleWindowMs {
            return .retainedStale
        }
        return .expired
    }
}

/// 单条原始电量观测
public struct BatteryObservation: Equatable, Sendable {
    public let battery: BatterySnapshot
    public let source: BatteryObservationSource
    public let precision: BatteryObservationPrecision
    /// 充电位是否权威（仅 IOPS 唯一命中或控制通道明确上报时为 true）
    public let chargingAuthoritative: Bool
    public let observedAtMs: UInt64?

    public init(
        battery: BatterySnapshot,
        source: BatteryObservationSource,
        precision: BatteryObservationPrecision,
        chargingAuthoritative: Bool,
        observedAtMs: UInt64?
    ) {
        self.battery = battery
        self.source = source
        self.precision = precision
        self.chargingAuthoritative = chargingAuthoritative
        self.observedAtMs = observedAtMs
    }
}

/// 融合后的单一真源结果：同时提供入库主样本与 UI 展示投影，保证两者充电位规则 100% 一致
public struct FusedBatteryResult: Equatable, Sendable {
    /// 入库主样本：严格保持原生 1% 数值，不混入 10% BLE 粗粒度数值；
    /// 无主源且辅助源已进入 `retainedStale`（15s–300s）时为 `nil`，仅保留展示投影而不写入陈旧样本。
    public let sampleBattery: BatterySnapshot?
    /// 展示投影：允许在辅助源未过期时兜底充电盒及缺失侧电量，充电位遵循同一套权威与互斥规则
    public let displayBattery: BatterySnapshot
    public let source: BatteryObservationSource
    public let precision: BatteryObservationPrecision
    public let chargingAuthoritative: Bool
    public let auxiliaryFreshness: AuxiliaryFreshness
}

/// 多源电量融合纯函数策略：统一接管展示层与入库层，彻底消除双份充电态规则分裂
public enum BatteryFusionPolicy {
    public static func fuse(
        primary: BatteryObservation?,
        auxiliary: BatteryObservation?,
        wear: BatteryWearSnapshot?,
        capabilities: BatteryCapabilities,
        nowMs: UInt64
    ) -> FusedBatteryResult? {
        let auxFreshness = AuxiliaryFreshness.evaluate(
            observedAtMs: auxiliary?.observedAtMs,
            nowMs: nowMs
        )
        let validPrimary = primary.flatMap { $0.battery.hasAnyValue ? $0 : nil }
        let validAux = auxiliary.flatMap { $0.battery.hasAnyValue ? $0 : nil }

        if let p = validPrimary {
            let allowDisplayAuxValues = validAux != nil && auxFreshness != .expired
            let allowBorrowAuxCharging = !p.chargingAuthoritative && validAux != nil && auxFreshness == .fresh

            let sampleBattery = buildBattery(
                left: p.battery.left,
                right: p.battery.right,
                caseBox: p.battery.caseBox,
                single: p.battery.single,
                primary: p,
                auxiliary: validAux,
                allowBorrowAuxCharging: allowBorrowAuxCharging,
                auxFreshness: auxFreshness,
                wear: wear,
                capabilities: capabilities
            )

            let displayBattery = buildBattery(
                left: allowDisplayAuxValues ? (p.battery.left ?? validAux?.battery.left) : p.battery.left,
                right: allowDisplayAuxValues ? (p.battery.right ?? validAux?.battery.right) : p.battery.right,
                caseBox: allowDisplayAuxValues ? (p.battery.caseBox ?? validAux?.battery.caseBox) : p.battery.caseBox,
                single: allowDisplayAuxValues ? (p.battery.single ?? validAux?.battery.single) : p.battery.single,
                primary: p,
                auxiliary: validAux,
                allowBorrowAuxCharging: allowBorrowAuxCharging,
                auxFreshness: auxFreshness,
                wear: wear,
                capabilities: capabilities
            )

            return FusedBatteryResult(
                sampleBattery: sampleBattery,
                displayBattery: displayBattery,
                source: p.source,
                precision: p.precision,
                chargingAuthoritative: p.chargingAuthoritative,
                auxiliaryFreshness: auxFreshness
            )
        }

        // 无主源（未连接或原生通道无读数）：仅在辅助源未过期时采用辅助源；
        // 其中 retainedStale（15s–300s）仅用于展示投影防闪空，不作为新鲜样本入库。
        guard let aux = validAux, auxFreshness != .expired else {
            return nil
        }
        let allowAuxCharging = auxFreshness == .fresh
        let singleWorn = (wear?.leftInEar == true) || (wear?.rightInEar == true)
        let fusedAux = BatterySnapshot(
            left: aux.battery.left,
            right: aux.battery.right,
            caseBox: aux.battery.caseBox,
            single: aux.battery.single,
            chargingLeft: sanitizeCharging(
                value: aux.battery.left,
                rawCharging: allowAuxCharging && aux.battery.chargingLeft,
                inEar: wear?.leftInEar,
                supportsChargingWhileWorn: capabilities.supportsChargingWhileWorn
            ),
            chargingRight: sanitizeCharging(
                value: aux.battery.right,
                rawCharging: allowAuxCharging && aux.battery.chargingRight,
                inEar: wear?.rightInEar,
                supportsChargingWhileWorn: capabilities.supportsChargingWhileWorn
            ),
            chargingCase: sanitizeCharging(
                value: aux.battery.caseBox,
                rawCharging: allowAuxCharging && aux.battery.chargingCase,
                inEar: nil,
                supportsChargingWhileWorn: true
            ),
            chargingSingle: sanitizeCharging(
                value: aux.battery.single,
                rawCharging: allowAuxCharging && aux.battery.chargingSingle,
                inEar: singleWorn ? true : nil,
                supportsChargingWhileWorn: capabilities.supportsChargingWhileWorn
            )
        )

        return FusedBatteryResult(
            sampleBattery: auxFreshness == .fresh ? fusedAux : nil,
            displayBattery: fusedAux,
            source: aux.source,
            precision: aux.precision,
            chargingAuthoritative: false,
            auxiliaryFreshness: auxFreshness
        )
    }

    private static func buildBattery(
        left: UInt8?,
        right: UInt8?,
        caseBox: UInt8?,
        single: UInt8?,
        primary: BatteryObservation,
        auxiliary: BatteryObservation?,
        allowBorrowAuxCharging: Bool,
        auxFreshness: AuxiliaryFreshness,
        wear: BatteryWearSnapshot?,
        capabilities: BatteryCapabilities
    ) -> BatterySnapshot {
        let singleWorn = (wear?.leftInEar == true) || (wear?.rightInEar == true)
        return BatterySnapshot(
            left: left,
            right: right,
            caseBox: caseBox,
            single: single,
            chargingLeft: resolveSideCharging(
                primaryVal: primary.battery.left,
                primaryCharging: primary.battery.chargingLeft,
                resolvedVal: left,
                auxCharging: auxiliary?.battery.chargingLeft,
                primaryAuthoritative: primary.chargingAuthoritative,
                allowBorrowAuxCharging: allowBorrowAuxCharging,
                auxFreshness: auxFreshness,
                inEar: wear?.leftInEar,
                supportsChargingWhileWorn: capabilities.supportsChargingWhileWorn
            ),
            chargingRight: resolveSideCharging(
                primaryVal: primary.battery.right,
                primaryCharging: primary.battery.chargingRight,
                resolvedVal: right,
                auxCharging: auxiliary?.battery.chargingRight,
                primaryAuthoritative: primary.chargingAuthoritative,
                allowBorrowAuxCharging: allowBorrowAuxCharging,
                auxFreshness: auxFreshness,
                inEar: wear?.rightInEar,
                supportsChargingWhileWorn: capabilities.supportsChargingWhileWorn
            ),
            chargingCase: resolveSideCharging(
                primaryVal: primary.battery.caseBox,
                primaryCharging: primary.battery.chargingCase,
                resolvedVal: caseBox,
                auxCharging: auxiliary?.battery.chargingCase,
                primaryAuthoritative: primary.chargingAuthoritative,
                allowBorrowAuxCharging: allowBorrowAuxCharging,
                auxFreshness: auxFreshness,
                inEar: nil,
                supportsChargingWhileWorn: true
            ),
            chargingSingle: resolveSideCharging(
                primaryVal: primary.battery.single,
                primaryCharging: primary.battery.chargingSingle,
                resolvedVal: single,
                auxCharging: auxiliary?.battery.chargingSingle,
                primaryAuthoritative: primary.chargingAuthoritative,
                allowBorrowAuxCharging: allowBorrowAuxCharging,
                auxFreshness: auxFreshness,
                inEar: singleWorn ? true : nil,
                supportsChargingWhileWorn: capabilities.supportsChargingWhileWorn
            )
        )
    }

    private static func resolveSideCharging(
        primaryVal: UInt8?,
        primaryCharging: Bool,
        resolvedVal: UInt8?,
        auxCharging: Bool?,
        primaryAuthoritative: Bool,
        allowBorrowAuxCharging: Bool,
        auxFreshness: AuxiliaryFreshness,
        inEar: Bool?,
        supportsChargingWhileWorn: Bool
    ) -> Bool {
        let rawCharging: Bool
        if primaryVal != nil {
            if primaryAuthoritative {
                rawCharging = primaryCharging
            } else {
                rawCharging = primaryCharging || (allowBorrowAuxCharging && (auxCharging ?? false))
            }
        } else {
            // 仅展示投影兜底出主源缺失的侧时进入此处：仅当辅助源处于 fresh 窗口才采信瞬态充电位
            rawCharging = (auxFreshness == .fresh) && (auxCharging ?? false)
        }
        return sanitizeCharging(
            value: resolvedVal,
            rawCharging: rawCharging,
            inEar: inEar,
            supportsChargingWhileWorn: supportsChargingWhileWorn
        )
    }

    private static func sanitizeCharging(
        value: UInt8?,
        rawCharging: Bool,
        inEar: Bool?,
        supportsChargingWhileWorn: Bool
    ) -> Bool {
        // 某侧无电量读数时绝不继承或伪造充电标志
        guard value != nil else { return false }
        // 入耳式设备在耳时物理互斥，强制压制旧广播残留的充电位
        if !supportsChargingWhileWorn && inEar == true {
            return false
        }
        return rawCharging
    }
}

#if canImport(LidPopFFI)
extension BatterySnapshot {
    init(ffi: FfiBatteryInfo) {
        self.init(
            left: ffi.left,
            right: ffi.right,
            caseBox: ffi.caseBox,
            single: ffi.single,
            chargingLeft: ffi.chargingLeft,
            chargingRight: ffi.chargingRight,
            chargingCase: ffi.chargingCase,
            chargingSingle: ffi.chargingSingle
        )
    }

    func toFfi() -> FfiBatteryInfo {
        FfiBatteryInfo(
            left: left,
            right: right,
            caseBox: caseBox,
            single: single,
            chargingLeft: chargingLeft,
            chargingRight: chargingRight,
            chargingCase: chargingCase,
            chargingSingle: chargingSingle
        )
    }
}

extension BatteryWearSnapshot {
    init(ffi: FfiWearState) {
        self.init(leftInEar: ffi.leftInEar, rightInEar: ffi.rightInEar)
    }
}

extension BatteryObservationSource {
    init(ffi: FfiBatterySource) {
        switch ffi {
        case .nativeIops: self = .nativeIops
        case .nativeIobt: self = .nativeIobt
        case .controlChannel: self = .controlChannel
        case .bleAdv, .systemEvent: self = .bleAdv
        }
    }

    func toFfi() -> FfiBatterySource {
        switch self {
        case .nativeIops: return .nativeIops
        case .nativeIobt: return .nativeIobt
        case .controlChannel: return .controlChannel
        case .bleAdv: return .bleAdv
        }
    }
}

extension BatteryObservationPrecision {
    func toFfi() -> FfiBatteryPrecision {
        switch self {
        case .exact1Pct: return .exact1Pct
        case .coarse10Pct: return .coarse10Pct
        case .none: return .none
        }
    }
}
#endif
