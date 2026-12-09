import Foundation
import IOKit
import LidPopFFI

/// 只读查询 IORegistry 里的蓝牙设备电量作为兜底。
/// 注意：macOS 27 实测对 Beats / Redmi 均无电量字段，返回 nil 属于正常情况。
public final class IORegistryBattery: @unchecked Sendable {
    public init() {}

    public func queryBattery(address: String) -> FfiBatteryInfo? {
        let targetMac = address.lowercased().replacingOccurrences(of: ":", with: "-")
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching("AppleDeviceManagementHIDEventService") else {
            return nil
        }
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            defer {
                IOObjectRelease(entry)
                entry = IOIteratorNext(iterator)
            }
            var propsRef: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(entry, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = propsRef?.takeRetainedValue() as? [String: Any] else {
                continue
            }
            let devAddr = (dict["DeviceAddress"] as? String)?.lowercased().replacingOccurrences(of: ":", with: "-")
            guard devAddr == targetMac else { continue }

            let single = (dict["BatteryPercent"] as? NSNumber)?.uint8Value
            let left = (dict["BatteryPercentLeft"] as? NSNumber)?.uint8Value
            let right = (dict["BatteryPercentRight"] as? NSNumber)?.uint8Value
            let caseBox = (dict["BatteryPercentCase"] as? NSNumber)?.uint8Value
            if single != nil || left != nil || right != nil || caseBox != nil {
                return FfiBatteryInfo(
                    left: left,
                    right: right,
                    caseBox: caseBox,
                    single: single,
                    chargingLeft: false,
                    chargingRight: false,
                    chargingCase: false,
                    chargingSingle: false
                )
            }
        }
        return nil
    }
}
