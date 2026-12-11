#!/usr/bin/env swift
// Phase 0 探测脚本：经典蓝牙已配对设备 / SDP / L2CAP / RFCOMM / IORegistry 电量。
//
// 用法：
//   swift scripts/probe-macos-bt.swift list [--sdp-refresh <名称或MAC>] [--device <名称或MAC>] [--json]
//   swift scripts/probe-macos-bt.swift ioreg
//   swift scripts/probe-macos-bt.swift test-l2cap <名称关键词或MAC> [--psm 0x1001] [--anc off|anc|transparency|adaptive]
//   swift scripts/probe-macos-bt.swift test-rfcomm <名称关键词或MAC> [--channel N]
//   swift scripts/probe-macos-bt.swift probe-apple <名称关键词或MAC> [--mode off|anc|transparency|adaptive]
//   所有子命令都可加 --out <文件> 把输出同时写入日志（以 .app 启动时用它取回结果）
//
// 推荐用 scripts/run-probe-app.sh 打成 .app 再跑，系统才会给蓝牙权限。
//
// 注意：首次运行时系统可能弹出蓝牙权限请求，需要给运行脚本的终端授权。

import Foundation
import IOBluetooth
import CoreAudio
import ObjectiveC
import AppKit

// MARK: - 日志（同时输出到终端和 --out 指定的文件）

/// 日志文件句柄；以 .app 方式启动时没有终端，靠这个文件把结果带回来
var logFileHandle: FileHandle? = nil

func log(_ message: String) {
    print(message)
    fflush(stdout)
    if let h = logFileHandle, let data = (message + "\n").data(using: .utf8) {
        h.write(data)
    }
}

// MARK: - 工具函数

func hexString(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined(separator: " ")
}

func hexBytes(_ s: String) -> [UInt8] {
    s.split(separator: " ").compactMap { UInt8($0, radix: 16) }
}

/// 解析 "--key value" 形式的参数
func argValue(_ key: String, in args: [String]) -> String? {
    guard let i = args.firstIndex(of: key), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func pairedDevices() -> [IOBluetoothDevice] {
    (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
}

/// 判断设备是否匹配给定的名称关键词或 MAC
func deviceMatches(_ d: IOBluetoothDevice, key: String) -> Bool {
    let k = key.lowercased()
    let normKey = k.replacingOccurrences(of: "-", with: ":")
    let normMac = (d.addressString ?? "").lowercased().replacingOccurrences(of: "-", with: ":")
    return (d.name ?? "").lowercased().contains(k) || (!normMac.isEmpty && normMac == normKey)
}

/// 按名称关键词或 MAC 查找设备
func findDevice(_ key: String) -> IOBluetoothDevice? {
    pairedDevices().first { deviceMatches($0, key: key) }
}

/// 把 SDP UUID（NSData 子类）格式化成可读字符串：2/4 字节用 0x 前缀，16 字节用标准写法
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
    // 取 ServiceClassIDList(0x0001) 里的 UUID，兼容多种嵌套形态
    guard let attr = record.getAttributeDataElement(0x0001) else { return "-" }
    var parts: [String] = []
    if let u = attr.getUUIDValue() { parts.append(formatSDPUUID(u)) }
    if let arr = attr.getArrayValue() {
        for item in arr {
            if let e = item as? IOBluetoothSDPDataElement {
                if let u = e.getUUIDValue() { parts.append(formatSDPUUID(u)) }
            } else if let u = item as? IOBluetoothSDPUUID {
                parts.append(formatSDPUUID(u))
            }
        }
    }
    return parts.isEmpty ? "-" : parts.joined(separator: ",")
}

func printServices(_ d: IOBluetoothDevice) {
    guard let services = d.services as? [IOBluetoothSDPServiceRecord], !services.isEmpty else {
        log("    (没有缓存的 SDP 服务记录，可加 --sdp-refresh 刷新)")
        return
    }
    for s in services {
        var ch: BluetoothRFCOMMChannelID = 0
        let hasRfcomm = s.getRFCOMMChannelID(&ch) == kIOReturnSuccess
        var psm: BluetoothL2CAPPSM = 0
        let hasL2cap = s.getL2CAPPSM(&psm) == kIOReturnSuccess
        log("    - 服务名=\(s.getServiceName() ?? "-")  UUID=\(uuidString(of: s))"
            + (hasRfcomm ? "  RFCOMM通道=\(ch)" : "")
            + (hasL2cap ? "  L2CAP_PSM=0x\(String(psm, radix: 16))" : ""))
    }
}

// MARK: - list

func cmdList(_ args: [String]) {
    let asJson = args.contains("--json")
    if let kw = argValue("--sdp-refresh", in: args) {
        for d in pairedDevices() where deviceMatches(d, key: kw) {
            if !asJson {
                log("刷新 SDP: \(d.name ?? "?") ...")
            }
            let r = d.performSDPQuery(nil)
            if !asJson {
                log("  performSDPQuery 返回 0x\(String(UInt32(bitPattern: r), radix: 16))")
            }
            // SDP 查询是异步的，简单等待数据回填
            RunLoop.current.run(until: Date().addingTimeInterval(4))
        }
    }
    var devices = pairedDevices()
    if let filter = argValue("--device", in: args) {
        devices = devices.filter { deviceMatches($0, key: filter) }
    }

    if asJson {
        let hostMac = IOBluetoothHostController.default()?.addressAsString() ?? ""
        var deviceEntries: [[String: Any]] = []
        for d in devices {
            var svcEntries: [[String: Any]] = []
            if let services = d.services as? [IOBluetoothSDPServiceRecord] {
                for s in services {
                    var ch: BluetoothRFCOMMChannelID = 0
                    let hasRfcomm = s.getRFCOMMChannelID(&ch) == kIOReturnSuccess
                    var psm: BluetoothL2CAPPSM = 0
                    let hasL2cap = s.getL2CAPPSM(&psm) == kIOReturnSuccess
                    var item: [String: Any] = [
                        "name": s.getServiceName() ?? "-",
                        "uuid": uuidString(of: s),
                    ]
                    if hasRfcomm { item["rfcomm_channel"] = Int(ch) }
                    if hasL2cap { item["l2cap_psm"] = String(format: "0x%x", psm) }
                    svcEntries.append(item)
                }
            }
            var entry: [String: Any] = [
                "name": d.name ?? "(无名)",
                "mac": d.addressString ?? "-",
                "connected": d.isConnected(),
                "services": svcEntries,
            ]
            if d.isConnected() {
                entry["rssi"] = Int(d.rawRSSI())
            }
            if let vid = probeCallUInt16(d, "vendorID") {
                entry["vendor_id"] = String(format: "0x%04X", vid)
            }
            if let pid = probeCallUInt16(d, "productID") {
                entry["product_id"] = String(format: "0x%04X", pid)
            }
            if let isApple = probeCallBool(d, "isAppleDevice") {
                entry["is_apple"] = isApple
            }
            deviceEntries.append(entry)
        }
        let payload: [String: Any] = [
            "host_mac": hostMac,
            "devices": deviceEntries,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            log(text)
        }
        return
    }

    log("已配对设备共 \(devices.count) 个：")
    for d in devices {
        let rssi = d.isConnected() ? "\(d.rawRSSI())" : "-"
        log("* \(d.name ?? "(无名)")  MAC=\(d.addressString ?? "-")  已连接=\(d.isConnected())  RSSI=\(rssi)")
        printServices(d)
    }
}

// MARK: - ioreg

func runCmd(_ path: String, _ args: [String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = Pipe()
    do { try p.run() } catch { return "(执行失败: \(error))" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: data, encoding: .utf8) ?? ""
}

func cmdIoreg() {
    // 只保留和电量、设备名相关的行，方便确认 IORegistry 里到底有哪些键
    let keys = ["BatteryPercent", "BatteryPercentLeft", "BatteryPercentRight", "BatteryPercentCase",
                "Product", "DeviceAddress", "AirPods", "Beats"]
    for cls in ["AppleDeviceManagementHIDEventService", "IOBluetoothDevice", "AppleBluetoothHIDKeyboard"] {
        let out = runCmd("/usr/sbin/ioreg", ["-r", "-l", "-c", cls])
        let lines = out.split(separator: "\n").filter { line in keys.contains { line.contains($0) } }
        log("== ioreg -c \(cls)  命中 \(lines.count) 行")
        lines.forEach { log(String($0)) }
    }
    // 兜底：全局搜索 BatteryPercent
    let all = runCmd("/usr/sbin/ioreg", ["-r", "-l"])
    let hits = all.split(separator: "\n").filter { $0.contains("BatteryPercent") }
    log("== 全局 BatteryPercent 相关行 \(hits.count) 条")
    hits.prefix(40).forEach { log(String($0)) }

    // 只读：system_profiler 里也可能带电量、连接状态等信息
    let sp = runCmd("/usr/sbin/system_profiler", ["SPBluetoothDataType"])
    let spKeys = ["Address", "Battery", "Connected", "Minor Type", "Product ID", "Vendor ID",
                  "Beats", "AirPods", "Redmi"]
    let spLines = sp.split(separator: "\n").filter { line in spKeys.contains { line.contains($0) } }
    log("== system_profiler SPBluetoothDataType 命中 \(spLines.count) 行")
    spLines.forEach { log(String($0)) }
}

// MARK: - L2CAP / RFCOMM 通道委托

final class ChannelDelegate: NSObject, IOBluetoothL2CAPChannelDelegate, IOBluetoothRFCOMMChannelDelegate {
    // async 打开的结果由回调带回：记录通道句柄与最终状态码
    var l2cap: IOBluetoothL2CAPChannel?
    var rfcomm: IOBluetoothRFCOMMChannel?
    var openStatus: IOReturn?

    @objc func l2capChannelOpenComplete(_ l2capChannel: IOBluetoothL2CAPChannel!, status error: IOReturn) {
        l2cap = l2capChannel
        openStatus = error
        log("  [L2CAP openComplete] \(ioReturnText(error))")
    }
    @objc func l2capChannelData(_ l2capChannel: IOBluetoothL2CAPChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        let d = Data(bytes: dataPointer, count: dataLength)
        log("  [L2CAP 收到 \(dataLength) 字节] \(hexString(d))")
    }
    @objc func l2capChannelClosed(_ l2capChannel: IOBluetoothL2CAPChannel!) {
        log("  [L2CAP 通道已关闭]")
    }
    @objc func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        rfcomm = rfcommChannel
        openStatus = error
        log("  [RFCOMM openComplete] \(ioReturnText(error))")
    }
    @objc func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        let d = Data(bytes: dataPointer, count: dataLength)
        log("  [RFCOMM 收到 \(dataLength) 字节] \(hexString(d))")
    }
    @objc func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        log("  [RFCOMM 通道已关闭]")
    }
}

/// 跑 RunLoop 等 async 打开结果，最多等 timeout 秒
func waitOpen(_ delegate: ChannelDelegate, timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while delegate.openStatus == nil && Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.2))
    }
    return delegate.openStatus != nil
}

func ioReturnText(_ r: IOReturn) -> String {
    "0x" + String(UInt32(bitPattern: r), radix: 16) + (r == kIOReturnSuccess ? " (成功)" : " (失败)")
}

// MARK: - test-l2cap

func cmdL2cap(_ args: [String]) {
    guard args.count >= 1, let d = findDevice(args[0]) else {
        log("未找到匹配的已配对设备: \(args.first ?? "")"); return
    }
    guard d.isConnected() else { log("设备 \(d.name ?? "?") 当前未连接，请先在系统里连上"); return }

    let psmText = argValue("--psm", in: args) ?? "0x1001"
    let psm = UInt16(psmText.replacingOccurrences(of: "0x", with: ""), radix: 16) ?? 0x1001
    let delegate = ChannelDelegate()
    var channel: IOBluetoothL2CAPChannel? = nil

    log("尝试打开 L2CAP 通道: 设备=\(d.name ?? "?") PSM=0x\(String(psm, radix: 16))")
    // 改用 async 打开：macOS 27 上同步接口统一返回 kIOReturnError，异步接口才能拿到真实结果
    let r = d.openL2CAPChannelAsync(&channel, withPSM: psm, delegate: delegate)
    log("openL2CAPChannelAsync 立即返回 \(ioReturnText(r))")
    // 官方文档：打开流程要等「在 channel 上注册了 incoming data listener」才完成，
    // open 时传的 delegate 不算，必须再显式 setDelegate 一次
    if let ch = channel {
        log("channel.setDelegate -> \(ioReturnText(ch.setDelegate(delegate)))")
    }
    guard waitOpen(delegate, timeout: 5) else {
        log("等待 openComplete 超时（5s），回调未到达")
        return
    }
    guard delegate.openStatus == kIOReturnSuccess else {
        log("openComplete 状态=\(ioReturnText(delegate.openStatus ?? 0))，通道未打开")
        return
    }
    let ch = delegate.l2cap ?? channel
    log("通道已打开: PSM=0x\(String(psm, radix: 16))  channel=\(String(describing: ch))")

    func send(_ label: String, _ bytes: [UInt8]) {
        guard let ch = ch else { return }
        var b = bytes
        let wr = ch.writeSync(&b, length: UInt16(b.count))
        log("发送 \(label): \(hexString(Data(bytes))) -> \(ioReturnText(wr))")
    }

    // 握手包（来自社区资料，待实测）
    send("握手", hexBytes("00 00 04 00 01 00 02 00 00 00 00 00 00 00 00 00"))
    RunLoop.current.run(until: Date().addingTimeInterval(2))

    if let mode = argValue("--anc", in: args) {
        let map = ["off": 0x01, "anc": 0x02, "transparency": 0x03, "adaptive": 0x04]
        if let m = map[mode.lowercased()] {
            send("降噪切换(\(mode))", hexBytes("04 00 04 00 09 00 0d") + [UInt8(m), 0x00, 0x00, 0x00])
            RunLoop.current.run(until: Date().addingTimeInterval(3))
        } else {
            log("不识别的 --anc 取值: \(mode)")
        }
    } else {
        // 没指定降噪时多监听几秒，看设备是否主动推送电量等通知
        RunLoop.current.run(until: Date().addingTimeInterval(3))
    }
    ch?.close()
}

// MARK: - test-rfcomm

func cmdRfcomm(_ args: [String]) {
    guard args.count >= 1, let d = findDevice(args[0]) else {
        log("未找到匹配的已配对设备: \(args.first ?? "")"); return
    }
    guard d.isConnected() else { log("设备 \(d.name ?? "?") 当前未连接，请先在系统里连上"); return }

    var channelID: BluetoothRFCOMMChannelID = 0
    if let c = argValue("--channel", in: args), let v = UInt8(c) {
        channelID = v
    } else {
        // 在 SDP 里找名称含 miwear / xiaoai、或 UUID 含 df21fe2c / fd2d 的 RFCOMM 服务
        let services = (d.services as? [IOBluetoothSDPServiceRecord]) ?? []
        for s in services {
            let name = (s.getServiceName() ?? "").lowercased()
            let u = uuidString(of: s).lowercased()
            if name.contains("miwear") || name.contains("xiaoai") || u.contains("df21fe2c") || u.contains("fd2d") {
                var ch: BluetoothRFCOMMChannelID = 0
                if s.getRFCOMMChannelID(&ch) == kIOReturnSuccess { channelID = ch; break }
            }
        }
        if channelID == 0 {
            log("SDP 里没找到 miwear/xiaoai/df21fe2c/fd2d 服务。可先 list --sdp-refresh 刷新，或手动指定 --channel 24 / 21 / 30")
            return
        }
    }

    let delegate = ChannelDelegate()
    var channel: IOBluetoothRFCOMMChannel? = nil
    log("尝试打开 RFCOMM 通道: 设备=\(d.name ?? "?") 通道=\(channelID)")
    // 同 test-l2cap：改 async 打开，拿真实回调结果
    let r = d.openRFCOMMChannelAsync(&channel, withChannelID: channelID, delegate: delegate)
    log("openRFCOMMChannelAsync 立即返回 \(ioReturnText(r))")
    // 同 test-l2cap：在 channel 上显式 setDelegate，注册数据监听后打开流程才会完成
    if let ch = channel {
        log("channel.setDelegate -> \(ioReturnText(ch.setDelegate(delegate)))")
    }
    guard waitOpen(delegate, timeout: 5) else {
        log("等待 openComplete 超时（5s），回调未到达")
        return
    }
    guard delegate.openStatus == kIOReturnSuccess else {
        log("openComplete 状态=\(ioReturnText(delegate.openStatus ?? 0))，通道未打开")
        return
    }
    let ch = delegate.rfcomm ?? channel
    log("已打开，监听 5 秒，看耳机是否主动发包……")
    RunLoop.current.run(until: Date().addingTimeInterval(5))
    ch?.close()
}

// MARK: - probe-apple（macOS 原生私有属性 + CoreAudio HAL 'lstm'/'lsms' 探测）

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

private func probeSetUInt8(_ obj: NSObject, _ selName: String, _ val: UInt8) -> Bool {
    let sel = Selector(selName)
    guard obj.responds(to: sel), let imp = obj.method(for: sel) else { return false }
    typealias Fn = @convention(c) (NSObject, Selector, UInt8) -> Void
    unsafeBitCast(imp, to: Fn.self)(obj, sel, val)
    return true
}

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
            for c in ctrls where seen.insert(c).inserted {
                res.append((c, "ctrl(\(c)->\(devId))"))
            }
        }
    }

    for (sn, sc) in [("glob", kAudioObjectPropertyScopeGlobal), ("out", kAudioObjectPropertyScopeOutput), ("in", kAudioObjectPropertyScopeInput)] {
        var sAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: sc, mElement: kAudioObjectPropertyElementMain)
        var sSz: UInt32 = 0
        if AudioObjectHasProperty(devId, &sAddr), AudioObjectGetPropertyDataSize(devId, &sAddr, 0, nil, &sSz) == noErr, sSz > 0 {
            var streams = [AudioObjectID](repeating: 0, count: Int(sSz) / MemoryLayout<AudioObjectID>.size)
            if AudioObjectGetPropertyData(devId, &sAddr, 0, nil, &sSz, &streams) == noErr {
                for s in streams where seen.insert(s).inserted {
                    res.append((s, "stream(\(s),\(sn)->\(devId))"))
                }
            }
        }
    }
    return res
}

func cmdProbeApple(_ args: [String]) {
    guard let key = args.first else {
        log("用法: probe-apple <名称关键词或MAC> [--mode off|anc|transparency|adaptive]")
        return
    }
    guard let d = findDevice(key) else {
        log("未找到设备: \(key)")
        return
    }
    let mac = d.addressString ?? "-"
    let macDash = mac.uppercased().replacingOccurrences(of: ":", with: "-")
    log("== Apple/Beats 原生属性探测: \(d.name ?? "?") (\(mac)) connected=\(d.isConnected())")
    log("  vendorID=\(probeCallUInt16(d, "vendorID").map { String(format: "0x%04X", $0) } ?? "nil")  productID=\(probeCallUInt16(d, "productID").map { String(format: "0x%04X", $0) } ?? "nil")")
    log("  isAppleDevice=\(probeCallBool(d, "isAppleDevice").map(String.init) ?? "nil")  isANCSupported=\(probeCallBool(d, "isANCSupported").map(String.init) ?? "nil")  isTransparencySupported=\(probeCallBool(d, "isTransparencySupported").map(String.init) ?? "nil")  isInEarDetectionSupported=\(probeCallBool(d, "isInEarDetectionSupported").map(String.init) ?? "nil")")
    log("  listeningMode=\(probeCallUInt8(d, "listeningMode").map(String.init) ?? "nil")  listeningModeConfigs=\(probeCallUInt32(d, "listeningModeConfigs").map { String(format: "0x%08X", $0) } ?? "nil")")
    log("  inEar=\(probeCallBool(d, "inEar").map(String.init) ?? "nil")  primaryInEar=\(probeCallUInt8(d, "primaryInEar").map(String.init) ?? "nil")  secondaryInEar=\(probeCallUInt8(d, "secondaryInEar").map(String.init) ?? "nil")")
    log("  battery L=\(probeCallUInt8(d, "batteryPercentLeft").map(String.init) ?? "nil") R=\(probeCallUInt8(d, "batteryPercentRight").map(String.init) ?? "nil") Case=\(probeCallUInt8(d, "batteryPercentCase").map(String.init) ?? "nil") Single=\(probeCallUInt8(d, "batteryPercentSingle").map(String.init) ?? "nil")")

    let allDevices = probeAllAudioDevices()
    log("== CoreAudio 全部蓝牙音频设备:")
    var matchedDevices: [(AudioDeviceID, String)] = []
    for id in allDevices {
        let uid = probeAudioString(id, kAudioDevicePropertyDeviceUID) ?? "?"
        let name = probeAudioString(id, kAudioObjectPropertyName) ?? "?"
        let t = probeAudioUInt32(id, kAudioDevicePropertyTransportType) ?? 0
        let hasOut = probeHasStreams(id, scope: kAudioObjectPropertyScopeOutput)
        let hasIn = probeHasStreams(id, scope: kAudioObjectPropertyScopeInput)
        let isBt = t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE
        if isBt || uid.uppercased().contains(macDash) {
            log("  * id=\(id) name=\(name) uid=\(uid) out=\(hasOut) in=\(hasIn) transport=0x\(String(t, radix: 16))")
        }
        if uid.uppercased().contains(macDash) {
            matchedDevices.append((id, uid))
        }
    }

    log("== 匹配 MAC (\(macDash)) 的端点及子对象探测 ('lstm' / 'lsms' / 'ssrc'):")
    var writableTargets: [(AudioObjectID, String, AudioObjectPropertyScope, String, UInt32)] = []
    let props: [(String, AudioObjectPropertySelector)] = [
        ("lstm", 0x6C73746D),
        ("lsms", 0x6C736D73),
        ("ssrc", 0x73737263),
    ]
    let scopes: [(String, AudioObjectPropertyScope)] = [
        ("global", kAudioObjectPropertyScopeGlobal),
        ("output", kAudioObjectPropertyScopeOutput),
        ("input", kAudioObjectPropertyScopeInput),
    ]
    for (devId, uid) in matchedDevices {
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
                    log("  HIT \(pName) \(label)[\(sName)] size=\(sz) settable=\(settable.boolValue) getSt=\(gst) hex=\(hex)")
                    if pName == "lstm", settable.boolValue {
                        writableTargets.append((objId, label, scope, sName, sz))
                    }
                }
            }
        }
    }

    if let m = argValue("--mode", in: args) {
        let byte: UInt8 = switch m {
        case "off": 1
        case "anc": 2
        case "transparency": 3
        case "adaptive": 4
        default: 2
        }
        log("== 尝试通过 CoreAudio 'lstm' 切换聆听模式 -> \(m) (\(byte))")
        if writableTargets.isEmpty {
            log("  未发现任何可写的 CoreAudio 'lstm' 属性（仅靠 IOBluetoothDevice.setListeningMode: 不会真实下发硬件，已跳过）")
            return
        }
        for (objId, label, scope, sName, sz) in writableTargets {
            var pa = AudioObjectPropertyAddress(mSelector: 0x6C73746D, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            let st: OSStatus
            if sz == 1 {
                var v = byte
                st = AudioObjectSetPropertyData(objId, &pa, 0, nil, 1, &v)
            } else {
                var v = UInt32(byte)
                st = AudioObjectSetPropertyData(objId, &pa, 0, nil, UInt32(MemoryLayout<UInt32>.size), &v)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            var buf = [UInt8](repeating: 0, count: Int(sz))
            var rsz = sz
            let gst = AudioObjectGetPropertyData(objId, &pa, 0, nil, &rsz, &buf)
            let hex = buf.prefix(Int(rsz)).map { String(format: "%02x", $0) }.joined(separator: " ")
            log("  \(label)[\(sName)] setSt=\(st) 回读 getSt=\(gst) hex=\(hex)")
        }
    }
}

// MARK: - 入口

// 确保以 .app 方式运行时 AppKit 与主 RunLoop 就绪（不会弹窗）
_ = NSApplication.shared

var args = Array(CommandLine.arguments.dropFirst())
// 先把全局参数 --out <文件> 剥离，免得影响子命令的位置参数
if let i = args.firstIndex(of: "--out"), i + 1 < args.count {
    let path = args[i + 1]
    FileManager.default.createFile(atPath: path, contents: nil)
    logFileHandle = FileHandle(forWritingAtPath: path)
    args.removeSubrange(i...(i + 1))
}
guard let sub = args.first else {
    log("子命令: list | ioreg | test-l2cap | test-rfcomm | probe-apple（详见文件头部注释）")
    exit(0)
}
let rest = Array(args.dropFirst())
switch sub {
case "list": cmdList(rest)
case "ioreg": cmdIoreg()
case "test-l2cap": cmdL2cap(rest)
case "test-rfcomm": cmdRfcomm(rest)
case "probe-apple": cmdProbeApple(rest)
default: log("未知子命令: \(sub)")
}
