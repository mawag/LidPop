// LidPop 单文件独立蓝牙协议采集 CLI（macOS）
// 零外部依赖（不需要源码、不需要 Rust、不需要 Python、不需要额外 App）：
//   1. 引导收集耳机品牌、型号、形态、真实电量与降噪状态快照
//   2. 通过 IOBluetooth / CoreAudio / ioreg 自动采集经典蓝牙 SDP、系统电量与 Apple/Beats 原生属性
//   3. 通过 CoreBluetooth 分动作引导录制 BLE 广播（输出 100% 兼容 lidpop-cli 的 RawBlePacket JSONL）
//   4. 内置隐私脱敏（一致性替换真实 MAC/本机尾号、个人设备名并屏蔽邻居名称）
//   5. 自动生成 report.md / device-info.json / ble-inspect.txt 并打成 .zip，引导上传或发送
//
// 构建方式：
//   ./scripts/build-macos.sh --capture             # 本机架构
//   ./scripts/build-macos.sh --universal --capture # arm64 + x86_64 通用二进制

import Foundation
import CoreBluetooth
import IOBluetooth
import CoreAudio
import AppKit

let kToolVersion = "0.1.0"
let kIssueURL = "https://github.com/mawag/LidPop/issues/new?template=device_support.yml"

// MARK: - 多语言支持（单文件零依赖：自动探测系统/终端语言，支持 --lang en|zh）

enum CaptureLang: String {
    case en
    case zh
}

var gLang: CaptureLang = .en

/// 解析语言代码（zh* -> .zh，en* -> .en，其余返回 nil）
func parseLangCode(_ raw: String) -> CaptureLang? {
    let low = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if low.hasPrefix("zh") { return .zh }
    if low.hasPrefix("en") { return .en }
    return nil
}

/// 自动探测当前语言：LIDPOP_LANG > LC_ALL/LC_MESSAGES/LANG > macOS 系统首选语言 > 英文兜底
func detectSystemLang() -> CaptureLang {
    let env = ProcessInfo.processInfo.environment
    if let override = env["LIDPOP_LANG"], let parsed = parseLangCode(override) {
        return parsed
    }
    for key in ["LC_ALL", "LC_MESSAGES", "LANG"] {
        if let val = env[key], !val.isEmpty, val != "C", val != "POSIX",
           let parsed = parseLangCode(val) {
            return parsed
        }
    }
    for pref in Locale.preferredLanguages {
        if let parsed = parseLangCode(pref) {
            return parsed
        }
    }
    return .en
}

/// 在正式解析参数前预扫描 --lang，保证 --help 与参数错误提示也走对应语言
func detectInitialLang(_ argv: [String]) -> CaptureLang {
    var i = 0
    while i < argv.count {
        let a = argv[i]
        if a == "--lang" {
            guard i + 1 < argv.count else {
                gLang = detectSystemLang()
                errLog(tr("参数 --lang 缺少语言值（可选: en / zh）", "Missing value for --lang (expected: en / zh)"))
                exit(1)
            }
            guard let parsed = parseLangCode(argv[i + 1]) else {
                let bad = argv[i + 1]
                gLang = detectSystemLang()
                errLog(tr("不支持的语言: \(bad)（可选: en / zh）", "Unsupported language: \(bad) (expected: en / zh)"))
                exit(1)
            }
            return parsed
        }
        if a.hasPrefix("--lang=") {
            let rawVal = String(a.dropFirst("--lang=".count))
            guard !rawVal.isEmpty, let parsed = parseLangCode(rawVal) else {
                gLang = detectSystemLang()
                errLog(tr("不支持的语言: \(rawVal)（可选: en / zh）", "Unsupported language: \(rawVal) (expected: en / zh)"))
                exit(1)
            }
            return parsed
        }
        i += 1
    }
    return detectSystemLang()
}

/// 单文件极简双语文案选择：中英成对内联，零外部文件依赖
func tr(_ zh: String, _ en: String) -> String {
    gLang == .zh ? zh : en
}

// MARK: - 终端样式与交互输入

let isTTY = isatty(STDOUT_FILENO) != 0
let cBold   = isTTY ? "\u{001B}[1m" : ""
let cDim    = isTTY ? "\u{001B}[2m" : ""
let cCyan   = isTTY ? "\u{001B}[36m" : ""
let cGreen  = isTTY ? "\u{001B}[32m" : ""
let cYellow = isTTY ? "\u{001B}[33m" : ""
let cRed    = isTTY ? "\u{001B}[31m" : ""
let cReset  = isTTY ? "\u{001B}[0m" : ""

func hr() {
    print("\(cDim)────────────────────────────────────────────────────────\(cReset)")
}

func stepTitle(_ title: String) {
    print("")
    hr()
    print("\(cBold)\(cCyan)\(title)\(cReset)")
    hr()
}

func info(_ msg: String) { print("\(cGreen)\(tr("[提示]", "[Info]"))\(cReset) \(msg)") }
func warn(_ msg: String) { print("\(cYellow)\(tr("[注意]", "[Note]"))\(cReset) \(msg)") }
func errLog(_ msg: String) { FileHandle.standardError.write(Data("\(cRed)\(tr("[错误]", "[Error]"))\(cReset) \(msg)\n".utf8)) }

func readInputLine(_ prompt: String) -> String {
    print(prompt, terminator: "")
    fflush(stdout)
    return (readLine() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
}

func ask(_ prompt: String, default defaultValue: String = "") -> String {
    let suffix = defaultValue.isEmpty ? ": " : " [\(defaultValue)]: "
    let v = readInputLine("\(prompt)\(suffix)")
    return v.isEmpty ? defaultValue : v
}

func askRequired(_ prompt: String) -> String {
    while true {
        let v = readInputLine("\(prompt): ")
        if !v.isEmpty { return v }
        warn(tr("这一项必填，麻烦写一下，方便后续对应机型。", "This field is required to identify the headphone model."))
    }
}

func askYN(_ prompt: String, defaultYes: Bool = false) -> Bool {
    let hint = defaultYes ? "[Y/n]" : "[y/N]"
    let v = readInputLine("\(prompt) \(hint): ").lowercased()
    if v.isEmpty { return defaultYes }
    return v == "y" || v == "yes"
}

func nowMs() -> UInt64 {
    UInt64(Date().timeIntervalSince1970 * 1000.0)
}

func hexCompact(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

func hexSpaced(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined(separator: " ")
}

func runProcess(_ path: String, _ args: [String], cwd: URL? = nil, stdinText: String? = nil) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    if let cwd = cwd { p.currentDirectoryURL = cwd }
    let outPipe = Pipe()
    let errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    if let text = stdinText {
        let inPipe = Pipe()
        p.standardInput = inPipe
        if let d = text.data(using: .utf8) {
            inPipe.fileHandleForWriting.write(d)
        }
        try? inPipe.fileHandleForWriting.close()
    }
    do {
        try p.run()
    } catch {
        return (-1, tr("(执行失败: \(error))", "(Execution failed: \(error))"))
    }
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: outData, encoding: .utf8) ?? "")
}

// MARK: - 命令行参数

struct Options {
    var lang: CaptureLang = gLang
    var outDir: String = (NSHomeDirectory() as NSString).appendingPathComponent("Desktop")
    var minRssi: Int = -78
    var skipBle: Bool = false
    var skipClassic: Bool = false
    var keepRaw: Bool = false
    // 内部自举模式：仅在裸进程 RFCOMM 回调超时时以临时 .app 身份调用
    var internalRfcommMac: String? = nil
    var internalRfcommChannel: UInt8? = nil
    var internalOutFile: String? = nil
}

func printUsage() {
    print(tr("""
    lidpop-capture \(kToolVersion) — LidPop 新耳机蓝牙协议傻瓜式采集与脱敏打包工具

    用法:
      lidpop-capture [选项...]

    无需源码、无需安装 Rust/Python，一个可执行文件即可引导完成信息收集、
    经典蓝牙 SDP/系统电量探测、BLE 广播分步录制、自动隐私脱敏并打包成 .zip。

    选项:
      --lang <en|zh>     指定界面与报告语言（默认自动检测系统/终端语言）
      --out-dir <目录>   压缩包保存目录（默认: ~/Desktop）
      --min-rssi <dBm>   BLE 录制最低信号强度过滤（默认: -78）
      --skip-ble         跳过 BLE 广播录制，仅采集经典蓝牙与系统信息
      --skip-classic     跳过经典蓝牙探测，仅录制 BLE 广播
      --keep-raw         保留未脱敏的临时目录路径供本地排查（默认结束自动清理）
      -v, --version      显示版本号
      -h, --help         显示本帮助信息
    """, """
    lidpop-capture \(kToolVersion) — Guided Bluetooth protocol capture & sanitization tool for LidPop

    Usage:
      lidpop-capture [options...]

    No source tree, Rust, or Python required. Guides you through collecting headphone info,
    probing Classic Bluetooth SDP/system battery, recording BLE ads, sanitizing personal data,
    and bundling everything into a .zip archive.

    Options:
      --lang <en|zh>     Set UI and report language (auto-detected from system/locale by default)
      --out-dir <dir>    Directory to save the .zip archive (default: ~/Desktop)
      --min-rssi <dBm>   Minimum RSSI filter for BLE recording (default: -78)
      --skip-ble         Skip BLE recording and only collect Classic BT & system info
      --skip-classic     Skip Classic BT probing and only record BLE advertisements
      --keep-raw         Keep the unsanitized temporary directory for local debugging
      -v, --version      Show version
      -h, --help         Show this help message
    """))
}

func parseArgs(_ argv: [String]) -> Options {
    var opt = Options()
    opt.lang = gLang
    var i = 0
    while i < argv.count {
        let a = argv[i]
        switch a {
        case "--lang":
            if i + 1 < argv.count { i += 1 }
        case _ where a.hasPrefix("--lang="):
            break
        case "--out-dir":
            if i + 1 < argv.count { opt.outDir = (argv[i + 1] as NSString).expandingTildeInPath; i += 1 }
        case "--min-rssi":
            if i + 1 < argv.count, let v = Int(argv[i + 1]) { opt.minRssi = v; i += 1 }
        case "--skip-ble":
            opt.skipBle = true
        case "--skip-classic":
            opt.skipClassic = true
        case "--keep-raw":
            opt.keepRaw = true
        case "--internal-rfcomm-listen":
            if i + 2 < argv.count {
                opt.internalRfcommMac = argv[i + 1]
                opt.internalRfcommChannel = UInt8(argv[i + 2])
                i += 2
            }
        case "--out":
            if i + 1 < argv.count { opt.internalOutFile = argv[i + 1]; i += 1 }
        case "-v", "--version":
            print("lidpop-capture \(kToolVersion)")
            exit(0)
        case "-h", "--help":
            printUsage()
            exit(0)
        default:
            errLog(tr("未知参数: \(a)（运行 --help 查看用法）", "Unknown option: \(a) (run --help for usage)"))
            exit(1)
        }
        i += 1
    }
    return opt
}

// MARK: - BLE 广播模型（与 crates/lidpop-core/src/model.rs 的 RawBlePacket 100% 对齐）

struct RawBlePacket: Codable {
    let timestamp_ms: UInt64
    let event_kind: String
    let peripheral_id: String
    var local_name: String?
    let rssi: Int?
    let tx_power: Int?
    var manufacturer_data: [String: String]
    var service_data: [String: String]
    let services: [String]
}

enum BleVendorFilter: String {
    case all
    case apple
    case xiaomi

    func matches(_ pkt: RawBlePacket) -> Bool {
        switch self {
        case .all:
            return true
        case .apple:
            return pkt.manufacturer_data["76"] != nil // 0x004C = 76
        case .xiaomi:
            if pkt.manufacturer_data["911"] != nil { return true } // 0x038F = 911
            let hit: (String) -> Bool = { s in
                let l = s.lowercased()
                return l.contains("0000fd2d-") || l.contains("0000fe95-")
            }
            return pkt.service_data.keys.contains(where: hit) || pkt.services.contains(where: hit)
        }
    }
}

/// 将 CoreBluetooth 的 16/32/128-bit CBUUID 统一展开为标准 128-bit 小写 UUID
func normalizeCBUUID(_ uuid: CBUUID) -> String {
    let s = uuid.uuidString.lowercased()
    if s.count == 4 {
        return "0000\(s)-0000-1000-8000-00805f9b34fb"
    }
    if s.count == 8 {
        return "\(s)-0000-1000-8000-00805f9b34fb"
    }
    return s
}

/// 基于 CoreBluetooth 的被动 BLE 扫描器
final class BleRecorder: NSObject, CBCentralManagerDelegate {
    private let queue = DispatchQueue(label: "io.github.mawag.lidpop.capture.ble")
    private var central: CBCentralManager!
    private let lock = NSLock()

    private var readySem = DispatchSemaphore(value: 0)
    private var state: CBManagerState = .unknown
    private var isRecording = false
    private var vendorFilter: BleVendorFilter = .all
    private var minRssi: Int = -78
    private var currentPackets: [RawBlePacket] = []

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: true])
    }

    func waitUntilReady(timeout: TimeInterval = 5.0) -> CBManagerState {
        _ = readySem.wait(timeout: .now() + timeout)
        lock.lock()
        let s = state
        lock.unlock()
        return s
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        lock.lock()
        state = central.state
        lock.unlock()
        if central.state != .unknown && central.state != .resetting {
            readySem.signal()
        }
    }

    func record(duration: TimeInterval, vendor: BleVendorFilter, minRssi: Int) -> [RawBlePacket] {
        lock.lock()
        self.vendorFilter = vendor
        self.minRssi = minRssi
        self.currentPackets = []
        self.isRecording = true
        lock.unlock()

        queue.async { [weak self] in
            guard let self = self, self.central.state == .poweredOn else { return }
            self.central.scanForPeripherals(
                withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
            )
        }

        Thread.sleep(forTimeInterval: duration)

        queue.sync {
            if self.central.isScanning {
                self.central.stopScan()
            }
        }

        lock.lock()
        self.isRecording = false
        let result = self.currentPackets
        self.currentPackets = []
        lock.unlock()
        return result
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let rssiVal = RSSI.intValue
        // CoreBluetooth 用 127 表示无效 RSSI
        if rssiVal == 127 || rssiVal < minRssi { return }

        var mfrMap: [String: String] = [:]
        if let mfrData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data, mfrData.count >= 2 {
            let companyId = UInt16(mfrData[0]) | (UInt16(mfrData[1]) << 8)
            let payload = mfrData.dropFirst(2)
            mfrMap[String(companyId)] = hexCompact(Data(payload))
        }

        var svcDataMap: [String: String] = [:]
        if let rawSvcData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] {
            for (k, v) in rawSvcData {
                svcDataMap[normalizeCBUUID(k)] = hexCompact(v)
            }
        }

        var svcList: [String] = []
        if let rawSvcs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] {
            svcList = rawSvcs.map { normalizeCBUUID($0) }
        }

        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let txPower = (advertisementData[CBAdvertisementDataTxPowerLevelKey] as? NSNumber)?.intValue

        let pkt = RawBlePacket(
            timestamp_ms: nowMs(),
            event_kind: "discovered",
            peripheral_id: peripheral.identifier.uuidString.lowercased(),
            local_name: localName,
            rssi: rssiVal,
            tx_power: txPower,
            manufacturer_data: mfrMap,
            service_data: svcDataMap,
            services: svcList
        )

        lock.lock()
        if isRecording && vendorFilter.matches(pkt) {
            currentPackets.append(pkt)
        }
        lock.unlock()
    }
}

/// 内置简易 BLE 字节跳变分析（等价于 lidpop-cli inspect 摘要）
func buildBleInspectReport(_ packets: [RawBlePacket]) -> String {
    if packets.isEmpty { return tr("未录制到任何 BLE 广播包。\n", "No BLE advertisement packets recorded.\n") }
    var grouped: [String: [RawBlePacket]] = [:]
    for p in packets { grouped[p.peripheral_id, default: []].append(p) }

    var lines: [String] = []
    lines.append(tr("总包数: \(packets.count)，独立广播源: \(grouped.count)", "Total packets: \(packets.count), unique sources: \(grouped.count)"))
    lines.append("")

    let sorted = grouped.sorted { a, b in
        let maxA = a.value.compactMap(\.rssi).max() ?? -127
        let maxB = b.value.compactMap(\.rssi).max() ?? -127
        if a.value.count != b.value.count { return a.value.count > b.value.count }
        return maxA > maxB
    }

    for (pid, list) in sorted {
        let rssis = list.compactMap(\.rssi)
        let rssiMin = rssis.min() ?? 0
        let rssiMax = rssis.max() ?? 0
        let names = Array(Set(list.compactMap(\.local_name))).sorted()
        let nameStr = names.isEmpty ? tr("(无名)", "(Unnamed)") : names.joined(separator: ", ")
        lines.append(tr(
            "=== 广播源 \(pid)  包数=\(list.count)  RSSI=[\(rssiMin)..\(rssiMax)]  名称=\(nameStr)",
            "=== Source \(pid)  packets=\(list.count)  RSSI=[\(rssiMin)..\(rssiMax)]  name=\(nameStr)"
        ))

        var mfrSamples: [String: [String]] = [:]
        var svcSamples: [String: [String]] = [:]
        for p in list {
            for (k, v) in p.manufacturer_data { mfrSamples[k, default: []].append(v) }
            for (k, v) in p.service_data { svcSamples[k, default: []].append(v) }
        }
        for (k, vals) in mfrSamples.sorted(by: { $0.key < $1.key }) {
            let uniq = Array(Set(vals)).sorted()
            let hexId = UInt16(k).map { String(format: "0x%04X", $0) } ?? k
            lines.append(tr(
                "  Manufacturer \(hexId): 出现 \(vals.count) 次，唯一载荷 \(uniq.count) 种",
                "  Manufacturer \(hexId): seen \(vals.count)x, \(uniq.count) unique payloads"
            ))
            for u in uniq.prefix(6) { lines.append("    \(u)") }
        }
        for (k, vals) in svcSamples.sorted(by: { $0.key < $1.key }) {
            let uniq = Array(Set(vals)).sorted()
            lines.append(tr(
                "  ServiceData \(k): 出现 \(vals.count) 次，唯一载荷 \(uniq.count) 种",
                "  ServiceData \(k): seen \(vals.count)x, \(uniq.count) unique payloads"
            ))
            for u in uniq.prefix(6) { lines.append("    \(u)") }
        }
        lines.append("")
    }
    return lines.joined(separator: "\n")
}

// MARK: - 经典蓝牙 SDP / RFCOMM / Apple CoreAudio 探测

private func probeCallBool(_ obj: NSObject, _ selName: String) -> Bool? {
    let sel = Selector(selName)
    guard obj.responds(to: sel), let imp = obj.method(for: sel) else { return nil }
    typealias Fn = @convention(c) (NSObject, Selector) -> Bool
    return unsafeBitCast(imp, to: Fn.self)(obj, sel)
}

private func probeCallUInt8(_ obj: NSObject, _ selName: String) -> UInt8? {
    let sel = Selector(selName)
    guard obj.responds(to: sel), let imp = obj.method(for: sel) else { return nil }
    typealias Fn = @convention(c) (NSObject, Selector) -> UInt8
    return unsafeBitCast(imp, to: Fn.self)(obj, sel)
}

private func probeCallUInt16(_ obj: NSObject, _ selName: String) -> UInt16? {
    let sel = Selector(selName)
    guard obj.responds(to: sel), let imp = obj.method(for: sel) else { return nil }
    typealias Fn = @convention(c) (NSObject, Selector) -> UInt16
    return unsafeBitCast(imp, to: Fn.self)(obj, sel)
}

private func probeCallUInt32(_ obj: NSObject, _ selName: String) -> UInt32? {
    let sel = Selector(selName)
    guard obj.responds(to: sel), let imp = obj.method(for: sel) else { return nil }
    typealias Fn = @convention(c) (NSObject, Selector) -> UInt32
    return unsafeBitCast(imp, to: Fn.self)(obj, sel)
}

func formatSDPUUID(_ uuid: IOBluetoothSDPUUID) -> String {
    let d = Data(referencing: uuid)
    let hex = d.map { String(format: "%02x", $0) }.joined()
    switch d.count {
    case 2, 4:
        return "0x" + hex.uppercased()
    case 16:
        let c = Array(hex)
        func seg(_ a: Int, _ b: Int) -> String { String(c[a..<b]) }
        return [seg(0, 8), seg(8, 12), seg(12, 16), seg(16, 20), seg(20, 32)].joined(separator: "-")
    default:
        return hex
    }
}

func uuidString(of record: IOBluetoothSDPServiceRecord) -> String {
    guard let attr = record.getAttributeDataElement(0x0001) else { return "-" }
    var parts: [String] = []
    if let u = attr.getUUIDValue() { parts.append(formatSDPUUID(u)) }
    if let arr = attr.getArrayValue() {
        for item in arr {
            if let e = item as? IOBluetoothSDPDataElement, let u = e.getUUIDValue() {
                parts.append(formatSDPUUID(u))
            } else if let u = item as? IOBluetoothSDPUUID {
                parts.append(formatSDPUUID(u))
            }
        }
    }
    return parts.isEmpty ? "-" : parts.joined(separator: ",")
}

struct SdpServiceInfo: Codable {
    let name: String
    let uuid: String
    let rfcomm_channel: Int?
    let l2cap_psm: String?
}

struct PairedBtDeviceInfo: Codable {
    let name: String
    let mac: String
    let connected: Bool
    let rssi: Int?
    let vendor_id: String?
    let product_id: String?
    let is_apple: Bool?
    let services: [SdpServiceInfo]
}

func pairedDevices() -> [IOBluetoothDevice] {
    (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
}

func inspectDevice(_ d: IOBluetoothDevice) -> PairedBtDeviceInfo {
    var svcs: [SdpServiceInfo] = []
    if let list = d.services as? [IOBluetoothSDPServiceRecord] {
        for s in list {
            var ch: BluetoothRFCOMMChannelID = 0
            let hasRfcomm = s.getRFCOMMChannelID(&ch) == kIOReturnSuccess
            var psm: BluetoothL2CAPPSM = 0
            let hasL2cap = s.getL2CAPPSM(&psm) == kIOReturnSuccess
            svcs.append(SdpServiceInfo(
                name: s.getServiceName() ?? "-",
                uuid: uuidString(of: s),
                rfcomm_channel: hasRfcomm ? Int(ch) : nil,
                l2cap_psm: hasL2cap ? String(format: "0x%x", psm) : nil
            ))
        }
    }
    return PairedBtDeviceInfo(
        name: d.name ?? tr("(无名)", "(Unnamed)"),
        mac: d.addressString ?? "-",
        connected: d.isConnected(),
        rssi: d.isConnected() ? Int(d.rawRSSI()) : nil,
        vendor_id: probeCallUInt16(d, "vendorID").map { String(format: "0x%04X", $0) },
        product_id: probeCallUInt16(d, "productID").map { String(format: "0x%04X", $0) },
        is_apple: probeCallBool(d, "isAppleDevice"),
        services: svcs
    )
}

func formatDeviceSdpText(_ dev: PairedBtDeviceInfo) -> String {
    var lines: [String] = []
    let rssiStr = dev.rssi.map(String.init) ?? "-"
    lines.append(tr(
        "* \(dev.name)  MAC=\(dev.mac)  已连接=\(dev.connected)  RSSI=\(rssiStr)",
        "* \(dev.name)  MAC=\(dev.mac)  connected=\(dev.connected)  RSSI=\(rssiStr)"
    ))
    if dev.vendor_id != nil || dev.product_id != nil {
        lines.append("  VendorID=\(dev.vendor_id ?? "-")  ProductID=\(dev.product_id ?? "-")  isApple=\(dev.is_apple.map(String.init) ?? "-")")
    }
    if dev.services.isEmpty {
        lines.append(tr("    (未发现 SDP 服务记录)", "    (No SDP service records found)"))
    } else {
        for s in dev.services {
            var line = tr("    - 服务名=\(s.name)  UUID=\(s.uuid)", "    - service=\(s.name)  UUID=\(s.uuid)")
            if let ch = s.rfcomm_channel { line += tr("  RFCOMM通道=\(ch)", "  RFCOMM_ch=\(ch)") }
            if let psm = s.l2cap_psm { line += "  L2CAP_PSM=\(psm)" }
            lines.append(line)
        }
    }
    return lines.joined(separator: "\n") + "\n"
}

func collectIoregOutput() -> String {
    var out: [String] = []
    let keys = ["BatteryPercent", "BatteryPercentLeft", "BatteryPercentRight", "BatteryPercentCase",
                "Product", "DeviceAddress", "AirPods", "Beats"]
    for cls in ["AppleDeviceManagementHIDEventService", "IOBluetoothDevice", "AppleBluetoothHIDKeyboard"] {
        let (_, text) = runProcess("/usr/sbin/ioreg", ["-r", "-l", "-c", cls])
        let lines = text.split(separator: "\n").filter { line in keys.contains { line.contains($0) } }
        out.append(tr("== ioreg -c \(cls)  命中 \(lines.count) 行", "== ioreg -c \(cls)  matched \(lines.count) lines"))
        out.append(contentsOf: lines.map(String.init))
    }
    let (_, all) = runProcess("/usr/sbin/ioreg", ["-r", "-l"])
    let hits = all.split(separator: "\n").filter { $0.contains("BatteryPercent") }
    out.append(tr("== 全局 BatteryPercent 相关行 \(hits.count) 条", "== Global BatteryPercent lines: \(hits.count)"))
    out.append(contentsOf: hits.prefix(40).map(String.init))

    let (_, sp) = runProcess("/usr/sbin/system_profiler", ["SPBluetoothDataType"])
    let spKeys = ["Address", "Battery", "Connected", "Minor Type", "Product ID", "Vendor ID",
                  "Beats", "AirPods", "Redmi", "Sony", "Bose", "Huawei", "Galaxy"]
    let spLines = sp.split(separator: "\n").filter { line in spKeys.contains { line.contains($0) } }
    out.append(tr("== system_profiler SPBluetoothDataType 命中 \(spLines.count) 行", "== system_profiler SPBluetoothDataType matched \(spLines.count) lines"))
    out.append(contentsOf: spLines.map(String.init))
    return out.joined(separator: "\n") + "\n"
}

// MARK: - Apple/Beats 只读属性与 CoreAudio 'lstm' 探测

private func probeAudioString(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var s: CFString = "" as CFString
    var sz = UInt32(MemoryLayout<CFString>.size)
    let st = withUnsafeMutablePointer(to: &s) { AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, $0) }
    return st == noErr ? (s as String) : nil
}

private func probeAudioUInt32(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> UInt32? {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var v: UInt32 = 0
    var sz = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &v) == noErr ? v : nil
}

private func probeHasStreams(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Bool {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var sz: UInt32 = 0
    return AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &sz) == noErr && sz > 0
}

private func probeAllAudioDevices() -> [AudioDeviceID] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var sz: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &sz) == noErr, sz > 0 else { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: Int(sz) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &sz, &ids) == noErr else { return [] }
    return ids
}

private func probeCollectSubObjects(_ devId: AudioDeviceID, uid: String) -> [(AudioObjectID, String)] {
    var res: [(AudioObjectID, String)] = [(devId, "dev(\(devId),\(uid))")]
    var seen: Set<AudioObjectID> = [devId]
    var cAddr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyControlList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var cSz: UInt32 = 0
    if AudioObjectHasProperty(devId, &cAddr), AudioObjectGetPropertyDataSize(devId, &cAddr, 0, nil, &cSz) == noErr, cSz > 0 {
        var ctrls = [AudioObjectID](repeating: 0, count: Int(cSz) / MemoryLayout<AudioObjectID>.size)
        if AudioObjectGetPropertyData(devId, &cAddr, 0, nil, &cSz, &ctrls) == noErr {
            for c in ctrls where seen.insert(c).inserted { res.append((c, "ctrl(\(c)->\(devId))")) }
        }
    }
    for (sn, sc) in [("glob", kAudioObjectPropertyScopeGlobal), ("out", kAudioObjectPropertyScopeOutput), ("in", kAudioObjectPropertyScopeInput)] {
        var sAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: sc, mElement: kAudioObjectPropertyElementMain)
        var sSz: UInt32 = 0
        if AudioObjectHasProperty(devId, &sAddr), AudioObjectGetPropertyDataSize(devId, &sAddr, 0, nil, &sSz) == noErr, sSz > 0 {
            var streams = [AudioObjectID](repeating: 0, count: Int(sSz) / MemoryLayout<AudioObjectID>.size)
            if AudioObjectGetPropertyData(devId, &sAddr, 0, nil, &sSz, &streams) == noErr {
                for s in streams where seen.insert(s).inserted { res.append((s, "stream(\(s),\(sn)->\(devId))")) }
            }
        }
    }
    return res
}

func collectAppleProbe(_ d: IOBluetoothDevice) -> String {
    var lines: [String] = []
    let mac = d.addressString ?? "-"
    let macDash = mac.uppercased().replacingOccurrences(of: ":", with: "-")
    lines.append(tr("== Apple/Beats 原生属性探测: \(d.name ?? "?") (\(mac)) connected=\(d.isConnected())", "== Apple/Beats native probe: \(d.name ?? "?") (\(mac)) connected=\(d.isConnected())"))
    lines.append("  vendorID=\(probeCallUInt16(d, "vendorID").map { String(format: "0x%04X", $0) } ?? "nil")  productID=\(probeCallUInt16(d, "productID").map { String(format: "0x%04X", $0) } ?? "nil")")
    lines.append("  isAppleDevice=\(probeCallBool(d, "isAppleDevice").map(String.init) ?? "nil")  isANCSupported=\(probeCallBool(d, "isANCSupported").map(String.init) ?? "nil")  isTransparencySupported=\(probeCallBool(d, "isTransparencySupported").map(String.init) ?? "nil")  isInEarDetectionSupported=\(probeCallBool(d, "isInEarDetectionSupported").map(String.init) ?? "nil")")
    lines.append("  listeningMode=\(probeCallUInt8(d, "listeningMode").map(String.init) ?? "nil")  listeningModeConfigs=\(probeCallUInt32(d, "listeningModeConfigs").map { String(format: "0x%08X", $0) } ?? "nil")")
    lines.append("  inEar=\(probeCallBool(d, "inEar").map(String.init) ?? "nil")  primaryInEar=\(probeCallUInt8(d, "primaryInEar").map(String.init) ?? "nil")  secondaryInEar=\(probeCallUInt8(d, "secondaryInEar").map(String.init) ?? "nil")")
    lines.append("  battery L=\(probeCallUInt8(d, "batteryPercentLeft").map(String.init) ?? "nil") R=\(probeCallUInt8(d, "batteryPercentRight").map(String.init) ?? "nil") Case=\(probeCallUInt8(d, "batteryPercentCase").map(String.init) ?? "nil") Single=\(probeCallUInt8(d, "batteryPercentSingle").map(String.init) ?? "nil")")

    var matched: [(AudioDeviceID, String)] = []
    for id in probeAllAudioDevices() {
        let uid = probeAudioString(id, kAudioDevicePropertyDeviceUID) ?? "?"
        if uid.uppercased().contains(macDash) {
            let name = probeAudioString(id, kAudioObjectPropertyName) ?? "?"
            let hasOut = probeHasStreams(id, scope: kAudioObjectPropertyScopeOutput)
            let hasIn = probeHasStreams(id, scope: kAudioObjectPropertyScopeInput)
            lines.append(tr("  CoreAudio 匹配端点: id=\(id) name=\(name) uid=\(uid) out=\(hasOut) in=\(hasIn)", "  CoreAudio matched endpoint: id=\(id) name=\(name) uid=\(uid) out=\(hasOut) in=\(hasIn)"))
            matched.append((id, uid))
        }
    }
    let props: [(String, AudioObjectPropertySelector)] = [("lstm", 0x6C73746D), ("lsms", 0x6C736D73), ("ssrc", 0x73737263)]
    let scopes: [(String, AudioObjectPropertyScope)] = [("global", kAudioObjectPropertyScopeGlobal), ("output", kAudioObjectPropertyScopeOutput), ("input", kAudioObjectPropertyScopeInput)]
    for (devId, uid) in matched {
        for (objId, label) in probeCollectSubObjects(devId, uid: uid) {
            for (pName, pSel) in props {
                for (sName, scope) in scopes {
                    var pa = AudioObjectPropertyAddress(mSelector: pSel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
                    guard AudioObjectHasProperty(objId, &pa) else { continue }
                    var sz: UInt32 = 0
                    AudioObjectGetPropertyDataSize(objId, &pa, 0, nil, &sz)
                    var settable: DarwinBoolean = false
                    AudioObjectIsPropertySettable(objId, &pa, &settable)
                    var buf = [UInt8](repeating: 0, count: Int(sz))
                    var rsz = sz
                    let gst = AudioObjectGetPropertyData(objId, &pa, 0, nil, &rsz, &buf)
                    let hex = buf.prefix(Int(rsz)).map { String(format: "%02x", $0) }.joined(separator: " ")
                    lines.append("  HIT \(pName) \(label)[\(sName)] size=\(sz) settable=\(settable.boolValue) getSt=\(gst) hex=\(hex)")
                }
            }
        }
    }
    return lines.joined(separator: "\n") + "\n"
}

// MARK: - RFCOMM 被动只读监听（带无感临时 .app 自举回退）

final class RfcommListenerDelegate: NSObject, IOBluetoothRFCOMMChannelDelegate {
    var rfcomm: IOBluetoothRFCOMMChannel?
    var openStatus: IOReturn?
    var logs: [String] = []

    @objc func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        rfcomm = rfcommChannel
        openStatus = error
        let statusText = error == kIOReturnSuccess ? tr("(成功)", "(OK)") : tr("(失败)", "(Failed)")
        logs.append("  [RFCOMM openComplete] 0x\(String(UInt32(bitPattern: error), radix: 16)) \(statusText)")
    }
    @objc func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        let d = Data(bytes: dataPointer, count: dataLength)
        logs.append(tr("  [RFCOMM 收到 \(dataLength) 字节] \(hexSpaced(d))", "  [RFCOMM rx \(dataLength) bytes] \(hexSpaced(d))"))
    }
    @objc func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        logs.append(tr("  [RFCOMM 通道已关闭]", "  [RFCOMM channel closed]"))
    }
}

func runRfcommPassiveListen(mac: String, channelID: UInt8) -> (timedOut: Bool, logText: String) {
    let normMac = mac.lowercased().replacingOccurrences(of: "-", with: ":")
    guard let d = pairedDevices().first(where: { ($0.addressString ?? "").lowercased().replacingOccurrences(of: "-", with: ":") == normMac }) else {
        return (false, tr("未找到设备: \(mac)\n", "Device not found: \(mac)\n"))
    }
    guard d.isConnected() else {
        return (false, tr("设备当前未连接，跳过 RFCOMM 监听。\n", "Device is not connected; skipping RFCOMM listener.\n"))
    }
    let delegate = RfcommListenerDelegate()
    var ch: IOBluetoothRFCOMMChannel? = nil
    delegate.logs.append(tr(
        "尝试被动打开 RFCOMM 通道 \(channelID)（只读监听 5 秒，不发送任何字节）",
        "Trying passive RFCOMM open on channel \(channelID) (read-only for 5s, sending 0 bytes)"
    ))
    let r = d.openRFCOMMChannelAsync(&ch, withChannelID: channelID, delegate: delegate)
    delegate.logs.append(tr(
        "openRFCOMMChannelAsync 返回 0x\(String(UInt32(bitPattern: r), radix: 16))",
        "openRFCOMMChannelAsync returned 0x\(String(UInt32(bitPattern: r), radix: 16))"
    ))
    if let c = ch {
        _ = c.setDelegate(delegate)
    }
    let deadline = Date().addingTimeInterval(5.0)
    while delegate.openStatus == nil && Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.2))
    }
    guard let status = delegate.openStatus else {
        delegate.logs.append(tr("等待 openComplete 超时（5s）", "Timed out waiting for openComplete (5s)"))
        return (true, delegate.logs.joined(separator: "\n") + "\n")
    }
    if status == kIOReturnSuccess {
        delegate.logs.append(tr("通道已打开，被动监听 5 秒...", "Channel open; listening passively for 5s..."))
        RunLoop.current.run(until: Date().addingTimeInterval(5.0))
        (delegate.rfcomm ?? ch)?.close()
    }
    return (false, delegate.logs.joined(separator: "\n") + "\n")
}

/// 若裸进程 RFCOMM 回调超时，把当前单二进制临时封装到 /tmp 下的 .app bundle 中执行一次
func runRfcommViaSelfBundle(mac: String, channelID: UInt8, workDir: URL) -> String {
    let exePath = CommandLine.arguments[0]
    let selfURL = URL(fileURLWithPath: exePath).resolvingSymlinksInPath()
    let appURL = workDir.appendingPathComponent("LidPopCaptureHelper.app")
    let macosDir = appURL.appendingPathComponent("Contents/MacOS")
    let helperBin = macosDir.appendingPathComponent("LidPopCaptureHelper")
    let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
    let outLog = workDir.appendingPathComponent("rfcomm-helper-\(channelID).log")

    do {
        try? FileManager.default.removeItem(at: appURL)
        try FileManager.default.createDirectory(at: macosDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: selfURL, to: helperBin)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>CFBundleIdentifier</key><string>io.github.mawag.lidpop.capture-helper</string>
          <key>CFBundleName</key><string>LidPopCaptureHelper</string>
          <key>CFBundleExecutable</key><string>LidPopCaptureHelper</string>
          <key>CFBundlePackageType</key><string>APPL</string>
          <key>LSUIElement</key><true/>
          <key>NSBluetoothAlwaysUsageDescription</key>
          <string>\(tr("LidPop 采集工具需要蓝牙权限以被动监听耳机通道。", "LidPop Capture needs Bluetooth access to passively listen on headphone channels."))</string>
        </dict>
        </plist>
        """
        try plist.write(to: plistURL, atomically: true, encoding: .utf8)
        _ = runProcess("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", appURL.path])
        _ = runProcess("/usr/bin/open", [
            "-W", "-n", appURL.path,
            "--args", "--lang", gLang.rawValue, "--internal-rfcomm-listen", mac, String(channelID), "--out", outLog.path
        ])
        defer {
            try? FileManager.default.removeItem(at: appURL)
            try? FileManager.default.removeItem(at: outLog)
        }
        if let text = try? String(contentsOf: outLog, encoding: .utf8), !text.isEmpty {
            return text
        }
    } catch {
        return tr("自举 .app 监听失败: \(error)\n", "Helper .app listener failed: \(error)\n")
    }
    return tr("自举 .app 未返回输出（可能是系统蓝牙权限未放行）。\n", "Helper .app returned no output (Bluetooth permission may not be granted).\n")
}

// MARK: - 隐私脱敏引擎

final class Sanitizer {
    let targetFake = ["02", "00", "00", "aa", "bb", "01"]
    let hostFake   = ["02", "00", "00", "cc", "dd", "ee"]
    private var macRegexes: [(NSRegularExpression, String)] = []
    private let genericMacRe = try! NSRegularExpression(pattern: "\\b([0-9a-fA-F]{2}[:-]){5}[0-9a-fA-F]{2}\\b")
    private let safeMacs: Set<String>
    let selectedName: String
    let deviceModel: String
    let redactName: Bool
    var actions: [String] = []

    init(targetMac: String, hostMac: String, selectedName: String, deviceModel: String, redactName: Bool) {
        self.selectedName = selectedName
        self.deviceModel = deviceModel
        self.redactName = redactName
        self.safeMacs = [
            targetFake.joined(separator: ":"), targetFake.joined(separator: "-"),
            hostFake.joined(separator: ":"), hostFake.joined(separator: "-")
        ]
        addMacReplacements(mac: targetMac, fake: targetFake, label: tr("目标耳机", "target headphones"))
        addMacReplacements(mac: hostMac, fake: hostFake, label: tr("本机蓝牙控制器", "host Bluetooth controller"))
        if redactName && !selectedName.isEmpty && selectedName != deviceModel {
            actions.append(tr(
                "已将系统设备名替换为通用型号名「\(deviceModel)」",
                "Replaced system device name with generic model name \"\(deviceModel)\""
            ))
        }
    }

    private func parseMacBytes(_ mac: String) -> [String]? {
        let re = try! NSRegularExpression(pattern: "[0-9a-fA-F]{2}")
        let ns = mac as NSString
        let matches = re.matches(in: mac, range: NSRange(location: 0, length: ns.length))
        let parts = matches.map { ns.substring(with: $0.range).lowercased() }
        return parts.count == 6 ? parts : nil
    }

    private func addMacReplacements(mac: String, fake: [String], label: String) {
        guard let bytes = parseMacBytes(mac) else { return }
        let seps = [":", "-", "", " "]
        // 完整 6 字节（正序/倒序）
        for sep in seps {
            addPattern(bytes.joined(separator: sep), fake.joined(separator: sep))
            let rev = Array(bytes.reversed()).joined(separator: sep)
            if rev != bytes.joined(separator: sep) {
                addPattern(rev, Array(fake.reversed()).joined(separator: sep))
            }
        }
        // 尾 3 字节（用于 BLE 广播内嵌主机/耳机 MAC 尾号）
        let rTail = Array(bytes[3..<6])
        let fTail = Array(fake[3..<6])
        for sep in seps {
            addPattern(rTail.joined(separator: sep), fTail.joined(separator: sep))
            let rev = Array(rTail.reversed()).joined(separator: sep)
            if rev != rTail.joined(separator: sep) {
                addPattern(rev, Array(fTail.reversed()).joined(separator: sep))
            }
        }
        actions.append(tr(
            "已将 \(label) 真实 MAC（含倒序与尾 3 字节）统一映射为 \(fake.joined(separator: ":"))",
            "Mapped \(label) real MAC (including reversed & last-3-byte forms) to \(fake.joined(separator: ":"))"
        ))
    }

    private func addPattern(_ raw: String, _ repl: String) {
        if let re = try? NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: raw), options: [.caseInsensitive]) {
            macRegexes.append((re, repl))
        }
    }

    func sanitizePayloadHex(_ hex: String) -> String {
        var s = hex
        for (re, repl) in macRegexes {
            s = re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: repl)
        }
        return s
    }

    func sanitizeText(_ input: String) -> String {
        var s = sanitizePayloadHex(input)
        if redactName && !selectedName.isEmpty && selectedName != deviceModel {
            s = s.replacingOccurrences(of: selectedName, with: deviceModel)
        }
        let ns = s as NSString
        let matches = genericMacRe.matches(in: s, range: NSRange(location: 0, length: ns.length))
        if !matches.isEmpty {
            let mut = NSMutableString(string: s)
            for m in matches.reversed() {
                let val = ns.substring(with: m.range)
                if safeMacs.contains(val.lowercased()) { continue }
                let sep = val.contains("-") ? "-" : ":"
                mut.replaceCharacters(in: m.range, with: ["02", "00", "00", "xx", "xx", "xx"].joined(separator: sep))
            }
            s = mut as String
        }
        return s
    }

    func sanitizePackets(_ packets: [RawBlePacket]) -> (packets: [RawBlePacket], redactedNames: Int) {
        var redacted = 0
        let out = packets.map { orig -> RawBlePacket in
            var p = orig
            if let ln = p.local_name, !ln.isEmpty {
                if !selectedName.isEmpty && ln.lowercased().contains(selectedName.lowercased()) {
                    p.local_name = redactName ? deviceModel : ln
                } else if ln.lowercased().contains(deviceModel.lowercased()) {
                    p.local_name = deviceModel
                } else {
                    p.local_name = "<redacted-other-device>"
                    redacted += 1
                }
            }
            for (k, v) in p.manufacturer_data { p.manufacturer_data[k] = sanitizePayloadHex(v) }
            for (k, v) in p.service_data { p.service_data[k] = sanitizePayloadHex(v) }
            return p
        }
        return (out, redacted)
    }
}

// MARK: - 采集报告数据结构

struct TimelineEntry: Codable {
    let stage: String
    let status: String
    let start_ms: UInt64
    let end_ms: UInt64
    let packets: Int
    let description: String
}

struct CaptureDeviceInfo: Codable {
    let schema_version: Int
    let captured_at: String
    let tool_version: String
    let system: [String: String]
    let device: [String: String]
    let battery_snapshot: [String: String]
    let ble_summary: [String: String]
    let timeline: [TimelineEntry]
    let sanitization: [String]
}

// MARK: - 主流程

let rawArgs = Array(CommandLine.arguments.dropFirst())
gLang = detectInitialLang(rawArgs)
let opts = parseArgs(rawArgs)

// 内部自举子模式：只负责在临时 .app 里跑 RFCOMM 监听并写日志退出
if let rMac = opts.internalRfcommMac, let rCh = opts.internalRfcommChannel {
    _ = NSApplication.shared
    let (_, logText) = runRfcommPassiveListen(mac: rMac, channelID: rCh)
    if let outFile = opts.internalOutFile {
        try? logText.write(toFile: outFile, atomically: true, encoding: .utf8)
    } else {
        print(logText)
    }
    exit(0)
}

let workDir = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("lidpop-capture-\(ProcessInfo.processInfo.processIdentifier)-\(Int(Date().timeIntervalSince1970))")
let sanDir = workDir.appendingPathComponent("sanitized")
try! FileManager.default.createDirectory(at: sanDir, withIntermediateDirectories: true)

defer {
    if opts.keepRaw {
        print("")
        warn(tr("已按 --keep-raw 保留临时工作目录：\(workDir.path)", "Kept temporary working directory (--keep-raw): \(workDir.path)"))
    } else {
        try? FileManager.default.removeItem(at: workDir)
    }
}

print("")
print("\(cBold)\(cCyan)🎧 \(tr("LidPop 新耳机协议录制与适配采集工具 (v\(kToolVersion))", "LidPop Headphone Protocol Capture Tool (v\(kToolVersion))"))\(cReset)")
print(tr("不用懂蓝牙协议，跟着提示一步步操作，全程大约 2~3 分钟。", "No Bluetooth protocol knowledge needed — just follow the prompts (~2–3 minutes)."))
print(tr("录完会自动脱敏（去掉你的真实 MAC 地址、个人姓名和邻居设备），并打包成一个 .zip 文件。", "Sensitive info (real MAC addresses, personal names, nearby devices) is automatically redacted before bundling into a .zip."))

// Step 1: 基础信息
stepTitle(tr("1/5 填写你的耳机基本信息", "1/5 Basic Headphone Info"))
print(tr("请选择耳机品牌（输入数字）：", "Select headphone brand (enter number):"))
print("  1) Apple / Beats")
print("  2) \(tr("小米 / Redmi", "Xiaomi / Redmi"))")
print("  3) \(tr("华为 / 荣耀", "Huawei / Honor"))")
print("  4) \(tr("三星 (Galaxy Buds)", "Samsung (Galaxy Buds)"))")
print("  5) \(tr("索尼 (Sony)", "Sony"))")
print("  6) Bose")
print("  7) \(tr("其他品牌（手动输入）", "Other (Enter manually)"))")

let brandChoice = ask(tr("输入编号", "Enter choice"), default: "1")
let brandName: String
let defaultBleVendor: BleVendorFilter
switch brandChoice {
case "1": brandName = "Apple / Beats"; defaultBleVendor = .apple
case "2": brandName = "Xiaomi / Redmi"; defaultBleVendor = .xiaomi
case "3": brandName = "Huawei / Honor"; defaultBleVendor = .all
case "4": brandName = "Samsung"; defaultBleVendor = .all
case "5": brandName = "Sony"; defaultBleVendor = .all
case "6": brandName = "Bose"; defaultBleVendor = .all
default:  brandName = askRequired(tr("请输入耳机品牌名称", "Enter headphone brand name")); defaultBleVendor = .all
}

let deviceModel = askRequired(tr(
    "请输入具体耳机型号（例如 AirPods Pro 2 / Sony WH-1000XM5 / FreeBuds Pro 3）",
    "Enter exact headphone model (e.g., AirPods Pro 2 / Sony WH-1000XM5 / FreeBuds Pro 3)"
))

print("")
print(tr("请选择耳机形态：", "Select form factor:"))
print("  1) \(tr("真无线入耳/半入耳 TWS（带充电盒，分左右耳）", "True Wireless Earbuds / TWS (left & right buds + charging case)"))")
print("  2) \(tr("头戴式 / 挂脖式（整体单电量，无独立充电盒）", "Over-Ear / Neckband (single battery, no charging case)"))")
let formChoice = ask(tr("输入编号", "Enter choice"), default: "1")
let isTWS = (formChoice != "2")
let formFactor = isTWS ? "tws" : "over_ear"
let formLabel = isTWS
    ? tr("真无线 TWS（左右耳 + 充电盒）", "TWS Earbuds (Left/Right + Case)")
    : tr("头戴式 / 挂脖式", "Over-Ear / Neckband")

let firmwareVer = ask(tr("固件版本（不知道直接回车跳过）", "Firmware version (press Enter to skip)"))
let colorEdition = ask(tr("颜色或版本备注，例如 USB-C 版 / 黑色（不知道直接回车跳过）", "Color or edition note, e.g., USB-C / Black (Enter to skip)"))
let featuresNote = ask(tr("耳机支持的功能（例如 降噪/通透/自适应/入耳检测/多设备连接，回车跳过）", "Supported features (e.g., ANC / Transparency / Adaptive / In-Ear Detection / Multipoint, Enter to skip)"))

// Step 2: 电量快照
stepTitle(tr("2/5 记录此刻的真实电量与状态（方便对齐协议字节）", "2/5 Current Battery & Status Snapshot (Helps Decode Bytes)"))
print(tr("建议打开手机上的耳机官方 App 或系统蓝牙页对照着填，不确定的项直接回车跳过。", "Check the official companion app or Bluetooth settings for reference; press Enter to skip anything unsure."))

var batLeft = "", batLeftChg = "unknown"
var batRight = "", batRightChg = "unknown"
var batCase = "", batCaseChg = "unknown"
var batSingle = "", batSingleChg = "unknown"
var lidState = ""

if isTWS {
    batLeft = ask(tr("左耳当前电量百分比（如 85，不知道直接回车）", "Left bud battery % (e.g., 85; Enter to skip)"))
    if !batLeft.isEmpty { batLeftChg = askYN(tr("  左耳现在正在充电吗？", "  Is the left bud currently charging?")) ? "yes" : "no" }
    batRight = ask(tr("右耳当前电量百分比（如 90，不知道直接回车）", "Right bud battery % (e.g., 90; Enter to skip)"))
    if !batRight.isEmpty { batRightChg = askYN(tr("  右耳现在正在充电吗？", "  Is the right bud currently charging?")) ? "yes" : "no" }
    batCase = ask(tr("充电盒当前电量百分比（如 60，不知道直接回车）", "Charging case battery % (e.g., 60; Enter to skip)"))
    if !batCase.isEmpty { batCaseChg = askYN(tr("  充电盒现在插着充电线或无线充吗？", "  Is the case plugged in or wireless charging?")) ? "yes" : "no" }
    lidState = ask(tr("记录电量时耳机盒的状态（如 开盖双耳在盒 / 佩戴中，回车跳过）", "Case/bud state right now (e.g., lid open with both buds in case / wearing; Enter to skip)"))
} else {
    batSingle = ask(tr("耳机当前电量百分比（如 75，不知道直接回车）", "Headphone battery % (e.g., 75; Enter to skip)"))
    if !batSingle.isEmpty { batSingleChg = askYN(tr("  耳机现在插着充电线吗？", "  Are the headphones currently charging?")) ? "yes" : "no" }
}

print("")
print(tr("当前降噪模式：", "Current noise-control mode:"))
print("  1) \(tr("关闭 (Off)", "Off"))")
print("  2) \(tr("降噪 (ANC)", "Active Noise Cancellation (ANC)"))")
print("  3) \(tr("通透 / 环境音 (Transparency)", "Transparency / Ambient Sound"))")
print("  4) \(tr("自适应 (Adaptive)", "Adaptive"))")
print("  5) \(tr("不支持降噪 / 不确定", "Not supported / Unsure"))")
let ancChoice = ask(tr("输入编号", "Enter choice"), default: "5")
let ancNow: String
switch ancChoice {
case "1": ancNow = "off"
case "2": ancNow = "anc"
case "3": ancNow = "transparency"
case "4": ancNow = "adaptive"
default:  ancNow = "unknown"
}
let extraNote = ask(tr("还有什么补充说明吗？（比如连着几台设备、特殊现象，回车跳过）", "Any extra notes? (e.g., multipoint active, quirks; Enter to skip)"))

// Step 3: 经典蓝牙与系统信息自动探测
var selectedMac = ""
var selectedName = ""
var selectedConnected = false
var selectedIsApple = false
var redactName = true
let hostMac = IOBluetoothHostController.default()?.addressAsString() ?? ""

var rawSdpInfo: PairedBtDeviceInfo? = nil
var rawSdpText = ""
var rawIoregText = ""
var rawAppleProbeText = ""
var rawRfcommText = ""

if !opts.skipClassic {
    stepTitle(tr("3/5 探测经典蓝牙服务与系统电量", "3/5 Probe Classic Bluetooth Services & System Battery"))
    print(tr("如果这副耳机还没和这台 Mac 配对/连接，建议现在先在系统蓝牙里连上（不连也能跳过）。", "If these headphones are not paired/connected to this Mac yet, pair them in System Settings first (or skip)."))
    _ = readInputLine(tr("准备好后按【回车】扫描已配对的蓝牙设备...", "Press [Enter] when ready to scan paired Bluetooth devices..."))

    let devs = pairedDevices().sorted { a, b in
        if a.isConnected() != b.isConnected() { return a.isConnected() }
        return (a.name ?? "") < (b.name ?? "")
    }
    if devs.isEmpty {
        warn(tr("未读到已配对设备（如弹出蓝牙权限提示请点「允许」），本次跳过经典蓝牙探测。", "No paired devices read (click Allow if a Bluetooth prompt appeared); skipping Classic BT probe."))
    } else {
        for (idx, d) in devs.enumerated() {
            let conn = d.isConnected() ? tr("已连接", "Connected") : tr("未连接", "Disconnected")
            print("  \(idx + 1)) [\(conn)] \(d.name ?? tr("(无名)", "(Unnamed)"))")
        }
        print("  0) \(tr("列表里没有我的耳机 / 暂时跳过经典蓝牙探测", "My headphones are not listed / Skip Classic BT probe"))")
        let choiceStr = ask(tr("请选择你的耳机编号", "Select your headphone number"), default: "0")
        if let n = Int(choiceStr), n >= 1 && n <= devs.count {
            let target = devs[n - 1]
            selectedMac = target.addressString ?? ""
            selectedName = target.name ?? tr("(无名)", "(Unnamed)")
            selectedConnected = target.isConnected()
            selectedIsApple = probeCallBool(target, "isAppleDevice") ?? false
            info(tr("已选中：\(selectedName)", "Selected: \(selectedName)"))

            if selectedName != deviceModel {
                redactName = askYN(
                    tr(
                        "脱敏时把系统里的设备名「\(selectedName)」替换成「\(deviceModel)」以防泄露个人姓名？",
                        "Replace system name \"\(selectedName)\" with \"\(deviceModel)\" during sanitization to hide personal names?"
                    ),
                    defaultYes: true
                )
            }

            info(tr("正在刷新并读取目标设备的 SDP 服务列表（大约需要 4 秒）...", "Querying target SDP service records (~4 seconds)..."))
            _ = target.performSDPQuery(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(4.0))
            let sdp = inspectDevice(target)
            rawSdpInfo = sdp
            rawSdpText = formatDeviceSdpText(sdp)

            info(tr("正在采集 macOS IORegistry 与系统蓝牙属性...", "Collecting macOS IORegistry & system Bluetooth info..."))
            rawIoregText = collectIoregOutput()

            if brandChoice == "1" || selectedIsApple {
                info(tr("检测到 Apple/Beats 生态设备，正在只读探测原生属性与 CoreAudio 端点...", "Apple/Beats device detected; probing native properties and CoreAudio endpoints..."))
                rawAppleProbeText = collectAppleProbe(target)
            }

            // 筛选疑似厂商控制 RFCOMM 通道
            if selectedConnected {
                let standardPrefixes = ["0x110B", "0x110C", "0x110E", "0x111E", "0x1108", "0x112F", "0x1132", "0x110A", "0x111F"]
                var candidates: [(Int, String, String)] = []
                var seenCh = Set<Int>()
                for s in sdp.services {
                    guard let ch = s.rfcomm_channel, !seenCh.contains(ch) else { continue }
                    let uuids = s.uuid.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    let isCustom = uuids.contains { u in
                        u != "-" && !standardPrefixes.contains(where: { u.uppercased().hasPrefix($0) })
                    }
                    if isCustom {
                        seenCh.insert(ch)
                        candidates.append((ch, s.name, s.uuid))
                    }
                }
                if !candidates.isEmpty {
                    print("")
                    info(tr("在 SDP 里发现了以下疑似厂商控制通道（RFCOMM）：", "Found potential vendor control RFCOMM channels in SDP:"))
                    for (ch, sname, suuid) in candidates {
                        print(tr("  - 通道 \(ch): 服务名=\(sname)  UUID=\(suuid)", "  - Channel \(ch): service=\(sname)  UUID=\(suuid)"))
                    }
                    if askYN(tr("是否对这些通道做一次只读监听（每个监听 5 秒，绝不发送任何字节）？", "Listen passively on these channels (5s each, read-only, 0 bytes sent)?"), defaultYes: true) {
                        var parts: [String] = []
                        for (ch, sname, suuid) in candidates {
                            info(tr("正在被动监听 RFCOMM 通道 \(ch)（5 秒）...", "Passively listening on RFCOMM channel \(ch) (5s)..."))
                            var header = "=== RFCOMM channel=\(ch) name=\(sname) uuid=\(suuid) ===\n"
                            let (timedOut, text) = runRfcommPassiveListen(mac: selectedMac, channelID: UInt8(ch))
                            if timedOut {
                                info(tr("裸进程回调超时，自动切换临时 .app 通道重试一次...", "CLI callback timed out; retrying once via temporary helper .app bundle..."))
                                header += runRfcommViaSelfBundle(mac: selectedMac, channelID: UInt8(ch), workDir: workDir)
                            } else {
                                header += text
                            }
                            parts.append(header)
                        }
                        rawRfcommText = parts.joined(separator: "\n")
                    }
                }
            }
        } else {
            info(tr("已跳过经典蓝牙探测。", "Skipped Classic BT probe."))
        }
    }
}

// Step 4: 分步骤 BLE 广播录制
var bleVendor = defaultBleVendor
var allBlePackets: [RawBlePacket] = []
var timeline: [TimelineEntry] = []

if !opts.skipBle {
    stepTitle(tr("4/5 分步骤录制 BLE 蓝牙广播", "4/5 Step-by-Step BLE Advertisement Capture"))
    print(tr(
        "小技巧：请把耳机（连同充电盒）放到距离这台 Mac \(cBold)30cm 以内\(cReset)，可以大幅过滤周围陌生人的耳机。",
        "Tip: Place the headphones (and case) within \(cBold)30 cm\(cReset) of this Mac to reduce interference from nearby devices."
    ))
    print(tr(
        "录制过滤策略：当前按品牌默认使用 --vendor \(cBold)\(bleVendor.rawValue)\(cReset)，信号阈值 --min-rssi \(opts.minRssi) dBm。",
        "Capture filter: --vendor \(cBold)\(bleVendor.rawValue)\(cReset) (default for selected brand), --min-rssi \(opts.minRssi) dBm."
    ))

    if bleVendor != .all {
        if askYN(tr("如果你不确定该型号是否走标准厂商广播，想改用全量抓包 (--vendor all) 吗？", "Not sure if this model uses standard vendor ads? Switch to capture all (--vendor all)?"), defaultYes: false) {
            bleVendor = .all
        }
    }

    let recorder = BleRecorder()
    let bleState = recorder.waitUntilReady(timeout: 5.0)
    if bleState != .poweredOn {
        warn(tr(
            "系统蓝牙状态异常（state=\(bleState.rawValue)）。请确认系统蓝牙已开启，并在「系统设置 → 隐私与安全性 → 蓝牙」中放行终端后重试；本次跳过 BLE 录制。",
            "Bluetooth unavailable (state=\(bleState.rawValue)). Ensure Bluetooth is on and allow your terminal under System Settings → Privacy & Security → Bluetooth. Skipping BLE capture."
        ))
    } else {
        let stages: [(String, Double, String)] = isTWS ? [
            ("baseline_closed", 8,  tr("先把双耳放进充电盒并【合上盒盖】，静置不动", "Place both buds in the case and [close the lid], keep still")),
            ("open_lid",        10, tr("【打开盒盖】，保持双耳留在盒内不动", "[Open the lid] and keep both buds inside the case")),
            ("take_left",       10, tr("【取出左耳】（右耳继续留在盒内，可选把左耳戴入耳中）", "[Take out the left bud] (keep right bud inside; optionally wear left bud)")),
            ("take_both",       10, tr("【再取出右耳】（双耳都在盒外，可选双耳佩戴）", "[Take out the right bud] (both buds out; optionally wear both)")),
            ("put_back_close",  12, tr("把双耳【放回充电盒并合上盒盖】，观察合盖后广播变化", "Put both buds [back in case and close the lid] to capture closing ads")),
            ("anc_or_charge",   10, tr("（可选）给充电盒插上充电线，或在手机/耳机上切换一次降噪模式", "(Optional) Plug in the case to charge, or switch ANC mode via phone/buds")),
        ] : [
            ("power_on",        10, tr("把耳机【开机】并放在 Mac 旁边", "[Power on] the headphones and place them near your Mac")),
            ("connected_idle",  10, tr("保持耳机【已连接状态】静置不动", "Keep headphones [connected and idle]")),
            ("anc_switch",      10, tr("在耳机上按按键或通过手机 App【切换降噪模式】（关闭→降噪→通透）", "[Cycle ANC modes] (Off -> ANC -> Transparency) via button or mobile app")),
            ("charging_or_off", 10, tr("（可选）给耳机【插上充电线】或【关机】", "(Optional) [Plug in charger] or [power off] the headphones")),
        ]

        print("")
        print(tr(
            "接下来共有 \(stages.count) 个小动作，每一步按【回车】开始，输入 \(cBold)s\(cReset) 跳过该步，输入 \(cBold)q\(cReset) 提前结束录制。",
            "There are \(stages.count) short steps ahead. Press [Enter] to start each step, type \(cBold)s\(cReset) to skip, or \(cBold)q\(cReset) to finish early."
        ))

        for (idx, st) in stages.enumerated() {
            print("")
            print("\(cBold)\(tr("[动作 \(idx + 1)/\(stages.count)]", "[Step \(idx + 1)/\(stages.count)]"))\(cReset) \(st.2)（\(tr("录制 \(Int(st.1)) 秒", "record \(Int(st.1))s"))）")
            let act = readInputLine(tr("准备好后按【回车】开始（输入 s 跳过 / q 结束录制）: ", "Press [Enter] when ready (s = skip, q = quit capture): ")).lowercased()
            if act == "q" {
                info(tr("已结束 BLE 录制。", "Finished BLE capture."))
                break
            }
            if act == "s" {
                timeline.append(TimelineEntry(stage: st.0, status: "skipped", start_ms: 0, end_ms: 0, packets: 0, description: st.2))
                continue
            }
            print("\(cCyan)>>> \(tr("正在录制（\(Int(st.1)) 秒），请保持动作...", "Recording (\(Int(st.1))s), please hold still..."))\(cReset)")
            let t0 = nowMs()
            let pkts = recorder.record(duration: st.1, vendor: bleVendor, minRssi: opts.minRssi)
            let t1 = nowMs()
            allBlePackets.append(contentsOf: pkts)
            timeline.append(TimelineEntry(stage: st.0, status: "recorded", start_ms: t0, end_ms: t1, packets: pkts.count, description: st.2))
            info(tr("本步骤录制完成，收到 \(pkts.count) 个广播包。", "Step complete: captured \(pkts.count) packets."))
        }

        if allBlePackets.isEmpty {
            warn(tr(
                "本次未录到 BLE 广播包。部分品牌（如 Sony/Bose/Huawei）本身不发开盖 BLE 广播，这属于正常现象，经典蓝牙数据同样很有用。",
                "No BLE advertisement packets were captured. Some brands (e.g., Sony/Bose/Huawei) do not emit lid-open BLE ads; Classic BT info is still very helpful."
            ))
        }
    }
}

// Step 5: 脱敏、生成报告与打包压缩
stepTitle(tr("5/5 自动隐私脱敏与打包压缩", "5/5 Auto-Sanitize & Bundle Archive"))

let sanitizer = Sanitizer(
    targetMac: selectedMac,
    hostMac: hostMac,
    selectedName: selectedName,
    deviceModel: deviceModel,
    redactName: redactName
)

let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
let lineEncoder = JSONEncoder()
lineEncoder.outputFormatting = [.sortedKeys]

// 1. 写入脱敏后的经典蓝牙 SDP / Apple 探测 / RFCOMM 监听
var sanSdpPreview = ""
if !rawSdpText.isEmpty {
    sanSdpPreview = sanitizer.sanitizeText(rawSdpText).trimmingCharacters(in: .whitespacesAndNewlines)
    try? (sanSdpPreview + "\n").write(to: sanDir.appendingPathComponent("classic-bt-sdp.txt"), atomically: true, encoding: .utf8)
}
if let sdpObj = rawSdpInfo, let data = try? encoder.encode(sdpObj), let str = String(data: data, encoding: .utf8) {
    let sanJson = sanitizer.sanitizeText(str)
    try? (sanJson + "\n").write(to: sanDir.appendingPathComponent("classic-bt-sdp.json"), atomically: true, encoding: .utf8)
}
if !rawAppleProbeText.isEmpty {
    try? sanitizer.sanitizeText(rawAppleProbeText).write(to: sanDir.appendingPathComponent("apple-probe.txt"), atomically: true, encoding: .utf8)
}
if !rawRfcommText.isEmpty {
    try? sanitizer.sanitizeText(rawRfcommText).write(to: sanDir.appendingPathComponent("rfcomm-listen.txt"), atomically: true, encoding: .utf8)
}

// 2. 过滤并脱敏 ioreg 输出
if !rawIoregText.isEmpty {
    let targetTokens = [selectedName, deviceModel, selectedMac, selectedMac.replacingOccurrences(of: ":", with: "-")]
        .filter { !$0.isEmpty }
        .map { $0.lowercased() }
    let kept = rawIoregText.split(separator: "\n").compactMap { sub -> String? in
        let line = String(sub)
        let low = line.lowercased()
        if line.hasPrefix("==") || low.contains("battery") || targetTokens.contains(where: { low.contains($0) }) {
            return sanitizer.sanitizeText(line)
        }
        return nil
    }
    try? (kept.joined(separator: "\n") + "\n").write(to: sanDir.appendingPathComponent("ioreg-battery.txt"), atomically: true, encoding: .utf8)
    sanitizer.actions.append(tr(
        "已过滤 ioreg / system_profiler 输出，仅保留电量相关字段与目标设备记录",
        "Filtered ioreg / system_profiler output to keep only battery fields and target device records"
    ))
}

// 3. 脱敏 BLE JSONL 并生成 ble-inspect.txt
var uniquePeripherals = 0
if !allBlePackets.isEmpty {
    let (sanPackets, redactedNames) = sanitizer.sanitizePackets(allBlePackets)
    uniquePeripherals = Set(sanPackets.map(\.peripheral_id)).count
    let lines = sanPackets.compactMap { p -> String? in
        guard let d = try? lineEncoder.encode(p) else { return nil }
        return String(data: d, encoding: .utf8)
    }
    try? (lines.joined(separator: "\n") + "\n").write(to: sanDir.appendingPathComponent("ble-capture.jsonl"), atomically: true, encoding: .utf8)
    let inspectText = buildBleInspectReport(sanPackets)
    try? inspectText.write(to: sanDir.appendingPathComponent("ble-inspect.txt"), atomically: true, encoding: .utf8)
    sanitizer.actions.append(tr(
        "已脱敏 BLE 抓包共 \(sanPackets.count) 条（涉及 \(uniquePeripherals) 个广播源，屏蔽非目标设备名称 \(redactedNames) 次）",
        "Sanitized \(sanPackets.count) BLE packets (\(uniquePeripherals) unique sources, redacted \(redactedNames) non-target device names)"
    ))
}

// 4. 收集系统环境
let macosVer = runProcess("/usr/bin/sw_vers", ["-productVersion"]).1.trimmingCharacters(in: .whitespacesAndNewlines)
let macosBuild = runProcess("/usr/bin/sw_vers", ["-buildVersion"]).1.trimmingCharacters(in: .whitespacesAndNewlines)
let hostArch = runProcess("/usr/bin/uname", ["-m"]).1.trimmingCharacters(in: .whitespacesAndNewlines)
let df = DateFormatter()
df.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
let captureTime = df.string(from: Date())
let stampDf = DateFormatter()
stampDf.dateFormat = "yyyyMMdd-HHmmss"
let stamp = stampDf.string(from: Date())

let deviceInfo = CaptureDeviceInfo(
    schema_version: 1,
    captured_at: captureTime,
    tool_version: kToolVersion,
    system: [
        "macos_version": macosVer,
        "macos_build": macosBuild,
        "arch": hostArch,
    ],
    device: [
        "brand": brandName,
        "model": deviceModel,
        "form_factor": formFactor,
        "form_label": formLabel,
        "firmware": firmwareVer,
        "color_or_edition": colorEdition,
        "features": featuresNote,
        "connected_to_mac": String(selectedConnected),
        "is_apple_device": String(selectedIsApple),
        "sanitized_mac": selectedMac.isEmpty ? "" : sanitizer.targetFake.joined(separator: ":"),
    ],
    battery_snapshot: [
        "left_percent": batLeft,
        "left_charging": batLeftChg,
        "right_percent": batRight,
        "right_charging": batRightChg,
        "case_percent": batCase,
        "case_charging": batCaseChg,
        "single_percent": batSingle,
        "single_charging": batSingleChg,
        "lid_state": lidState,
        "anc_mode": ancNow,
        "extra_note": extraNote,
    ],
    ble_summary: [
        "vendor_filter": opts.skipBle ? "none" : bleVendor.rawValue,
        "min_rssi": String(opts.minRssi),
        "total_packets": String(allBlePackets.count),
        "unique_peripherals": String(uniquePeripherals),
    ],
    timeline: timeline,
    sanitization: sanitizer.actions
)

if let infoData = try? encoder.encode(deviceInfo) {
    try? infoData.write(to: sanDir.appendingPathComponent("device-info.json"))
}

let sanSummaryBody = sanitizer.actions.isEmpty
    ? tr("- 本次未检测到需要替换的敏感字段", "- No sensitive fields required replacement")
    : sanitizer.actions.map { "- \($0)" }.joined(separator: "\n")
let sanSummaryHeader = tr("隐私脱敏说明\n============", "Sanitization Summary\n====================")
try? "\(sanSummaryHeader)\n\(sanSummaryBody)\n"
    .write(to: sanDir.appendingPathComponent("sanitization-summary.txt"), atomically: true, encoding: .utf8)

// 5. 生成可直接贴进 GitHub Issue 的 report.md
func fmtPct(_ v: String, _ chg: String) -> String {
    let clean = v.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "%", with: "")
    if clean.isEmpty { return tr("未知", "Unknown") }
    let suffix = chg == "yes"
        ? tr("（充电中）", " (charging)")
        : (chg == "no" ? tr("（未充电）", " (not charging)") : "")
    return "\(clean)%\(suffix)"
}

var batSummary: String
if isTWS {
    batSummary = tr(
        "左耳 \(fmtPct(batLeft, batLeftChg)) / 右耳 \(fmtPct(batRight, batRightChg)) / 充电盒 \(fmtPct(batCase, batCaseChg))",
        "Left \(fmtPct(batLeft, batLeftChg)) / Right \(fmtPct(batRight, batRightChg)) / Case \(fmtPct(batCase, batCaseChg))"
    )
    if !lidState.isEmpty {
        batSummary += tr("（状态：\(lidState)）", " (state: \(lidState))")
    }
} else {
    batSummary = tr("单电量 \(fmtPct(batSingle, batSingleChg))", "Battery \(fmtPct(batSingle, batSingleChg))")
}

let tlLines: String = timeline.isEmpty
    ? tr("- （未执行 BLE 录制）", "- (BLE capture was not run)")
    : timeline.map { t in
        t.status == "recorded"
            ? tr("- `\(t.stage)` (\(t.start_ms) ~ \(t.end_ms), \(t.packets) 包): \(t.description)", "- `\(t.stage)` (\(t.start_ms) ~ \(t.end_ms), \(t.packets) pkts): \(t.description)")
            : tr("- `\(t.stage)` (已跳过): \(t.description)", "- `\(t.stage)` (skipped): \(t.description)")
    }.joined(separator: "\n")

let reportLines = [
    tr("# 新耳机适配采集报告：\(brandName) \(deviceModel)", "# Headphone Capture Report: \(brandName) \(deviceModel)"),
    "",
    tr("- **采集时间**：\(captureTime)", "- **Captured At**: \(captureTime)"),
    tr("- **耳机品牌 / 型号**：\(brandName) / \(deviceModel)", "- **Brand / Model**: \(brandName) / \(deviceModel)"),
    tr("- **耳机形态**：\(formLabel)", "- **Form Factor**: \(formLabel)"),
    tr("- **固件版本**：\(firmwareVer.isEmpty ? "未知" : firmwareVer)", "- **Firmware**: \(firmwareVer.isEmpty ? "Unknown" : firmwareVer)"),
    tr("- **颜色 / 版本**：\(colorEdition.isEmpty ? "未填写" : colorEdition)", "- **Color / Edition**: \(colorEdition.isEmpty ? "N/A" : colorEdition)"),
    tr("- **支持功能**：\(featuresNote.isEmpty ? "未填写" : featuresNote)", "- **Features**: \(featuresNote.isEmpty ? "N/A" : featuresNote)"),
    tr("- **系统环境**：macOS \(macosVer) (\(macosBuild), \(hostArch))，lidpop-capture `v\(kToolVersion)`", "- **System**: macOS \(macosVer) (\(macosBuild), \(hostArch)), lidpop-capture `v\(kToolVersion)`"),
    "",
    tr("## 录制时的真实电量与状态", "## Battery & Status Snapshot"),
    tr("- **电量快照**：\(batSummary)", "- **Battery**: \(batSummary)"),
    tr("- **当前降噪模式**：`\(ancNow)`", "- **ANC Mode**: `\(ancNow)`"),
    tr("- **补充说明**：\(extraNote.isEmpty ? "无" : extraNote)", "- **Notes**: \(extraNote.isEmpty ? "None" : extraNote)"),
    "",
    tr("## BLE 广播录制时间轴", "## BLE Advertisement Timeline"),
    tr("- 过滤参数：`--vendor \(opts.skipBle ? "none" : bleVendor.rawValue) --min-rssi \(opts.minRssi)`", "- Filter: `--vendor \(opts.skipBle ? "none" : bleVendor.rawValue) --min-rssi \(opts.minRssi)`"),
    tr("- 总包数：\(allBlePackets.count)，涉及广播源：\(uniquePeripherals)", "- Total packets: \(allBlePackets.count), unique sources: \(uniquePeripherals)"),
    tlLines,
    "",
    tr("## 经典蓝牙 SDP 摘要（已脱敏）", "## Classic Bluetooth SDP Summary (Sanitized)"),
    "```text",
    sanSdpPreview.isEmpty ? tr("（未采集经典蓝牙 SDP 信息）", "(Classic Bluetooth SDP info was not collected)") : sanSdpPreview,
    "```",
    "",
    tr("## 隐私脱敏确认", "## Privacy Sanitization"),
    sanSummaryBody,
]
let reportMd = reportLines.joined(separator: "\n") + "\n"
try? reportMd.write(to: sanDir.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)

// 6. 自动打包为干净的 .zip
func makeSlug(_ brand: String, _ model: String) -> String {
    let firstBrand = brand.split(separator: "/").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
    let raw = (!firstBrand.isEmpty && model.lowercased().hasPrefix(firstBrand)) ? model : "\(brand)-\(model)"
    let allowed = CharacterSet.alphanumerics
    var out = ""
    var lastDash = false
    for scalar in raw.lowercased().unicodeScalars {
        if allowed.contains(scalar) {
            out.unicodeScalars.append(scalar)
            lastDash = false
        } else if !lastDash && !out.isEmpty {
            out.append("-")
            lastDash = true
        }
    }
    let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    return trimmed.isEmpty ? "headphones" : String(trimmed.prefix(48))
}

let slug = makeSlug(brandName, deviceModel)
let bundleName = "lidpop-capture-\(slug)-\(stamp)"
let bundleStage = workDir.appendingPathComponent(bundleName)
try? FileManager.default.copyItem(at: sanDir, to: bundleStage)

let outDirURL = URL(fileURLWithPath: opts.outDir)
try? FileManager.default.createDirectory(at: outDirURL, withIntermediateDirectories: true)
let zipURL = outDirURL.appendingPathComponent("\(bundleName).zip")
try? FileManager.default.removeItem(at: zipURL)

let (zipCode, zipOut) = runProcess("/usr/bin/zip", ["-rq", zipURL.path, bundleName], cwd: workDir)
if zipCode != 0 {
    errLog(tr("打包 zip 失败: \(zipOut)", "Failed to create zip archive: \(zipOut)"))
    exit(1)
}

let zipSize = runProcess("/usr/bin/du", ["-h", zipURL.path]).1.split(separator: "\t").first.map(String.init) ?? "?"

// MARK: - 汇总与提交引导

print("")
hr()
print("\(cBold)\(cGreen)🎉 \(tr("采集与脱敏打包完成！", "Capture & sanitization complete!"))\(cReset)")
hr()
print(tr("压缩包路径：\(cBold)\(zipURL.path)\(cReset)（大小 \(zipSize)）", "Archive path: \(cBold)\(zipURL.path)\(cReset) (size: \(zipSize))"))
print("")
print(tr("包内文件清单（均已完成隐私脱敏）：", "Archive contents (all privacy-sanitized):"))
let files = (try? FileManager.default.contentsOfDirectory(atPath: sanDir.path).sorted()) ?? []
for f in files { print("  - \(f)") }

print("")
print("\(cBold)\(tr("脱敏处理摘要：", "Sanitization summary:"))\(cReset)")
print(sanSummaryBody)

print("")
print("\(cBold)\(tr("接下来怎么提交给 LidPop 适配？", "How to submit this sample to LidPop:"))\(cReset)")
print(tr("  方式 1（推荐）：到 GitHub 提交「新耳机适配申请」Issue：", "  Option 1 (Recommended): Open a \"Device Support Request\" issue on GitHub:"))
print("    \(cCyan)\(kIssueURL)\(cReset)")
print(tr(
    "    把 \(cBold)\(zipURL.lastPathComponent)\(cReset) 直接拖进 Issue 文本框上传，并贴入 report.md 的内容即可。",
    "    Drag \(cBold)\(zipURL.lastPathComponent)\(cReset) into the issue description and paste the contents of report.md."
))
print(tr("  方式 2：如果不方便公开提 Issue，也可以直接把这个 .zip 压缩包发给项目维护者。", "  Option 2: If you prefer not to file a public issue, send this .zip directly to the maintainer."))
print("")

if askYN(tr("要把 report.md 报告内容复制到剪贴板，方便待会直接粘贴到 Issue 吗？", "Copy report.md to the clipboard so you can paste it into the issue?"), defaultYes: true) {
    _ = runProcess("/usr/bin/pbcopy", [], stdinText: reportMd)
    info(tr("已复制到剪贴板！", "Copied to clipboard!"))
}
if askYN(tr("要在 Finder 中定位这个压缩包吗？", "Reveal this archive in Finder?"), defaultYes: true) {
    _ = runProcess("/usr/bin/open", ["-R", zipURL.path])
}
if askYN(tr("要顺手在浏览器打开 GitHub 新建适配申请页面吗？", "Open the GitHub Device Support issue page in your browser?"), defaultYes: false) {
    _ = runProcess("/usr/bin/open", [kIssueURL])
}

print("")
print(tr("非常感谢帮忙实测！有了这份脱敏样本，后续适配这款耳机会快很多。", "Thank you for helping test! Having this sanitized sample makes supporting your headphones much faster."))
