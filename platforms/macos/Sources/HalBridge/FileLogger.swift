import Foundation

/// 日志级别，数值越大越重要。只有不低于当前级别的日志才会输出
public enum LidPopLogLevel: Int, CaseIterable, Identifiable, Comparable {
    case debug = 0
    case info = 1
    case error = 2

    public var id: Int { rawValue }

    /// 写入文件和界面选择器用的名字
    public var name: String {
        switch self {
        case .debug: return "debug"
        case .info: return "info"
        case .error: return "error"
        }
    }

    public var hint: String {
        switch self {
        case .debug: return "最详细，含蓝牙收发字节和设备广播"
        case .info: return "关键事件，如弹窗、连接、配置"
        case .error: return "只记录失败"
        }
    }

    public static func < (lhs: LidPopLogLevel, rhs: LidPopLogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// 统一文件日志：自动写入 ~/Library/Logs/LidPop/lidpop.log，方便排查与直接读取
public enum LidPopLogger {
    private static let lock = NSLock()
    private static let defaultsKey = "lidpop.logLevel"
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    public static let logURL: URL = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Logs/LidPop/lidpop.log")
    }()

    /// 当前日志级别，默认 error；持久化在 UserDefaults，重启后保留
    private static var cachedLevel: LidPopLogLevel = {
        if UserDefaults.standard.object(forKey: defaultsKey) != nil,
           let level = LidPopLogLevel(rawValue: UserDefaults.standard.integer(forKey: defaultsKey)) {
            return level
        }
        return .error
    }()

    /// 级别变化时的回调，用来把级别同步给 Rust 侧
    public static var onLevelChange: ((LidPopLogLevel) -> Void)?

    public static var level: LidPopLogLevel {
        get {
            lock.lock()
            defer { lock.unlock() }
            return cachedLevel
        }
        set {
            lock.lock()
            cachedLevel = newValue
            lock.unlock()
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
            announceLevel()
            onLevelChange?(newValue)
        }
    }

    /// 当前级别下，这个级别的日志会不会输出（界面里的内存日志也用它过滤）
    public static func isEnabled(_ level: LidPopLogLevel) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return level >= cachedLevel
    }

    public static func debug(_ tag: String, _ message: @autoclosure () -> String) {
        write(.debug, tag, message)
    }

    public static func info(_ tag: String, _ message: @autoclosure () -> String) {
        write(.info, tag, message)
    }

    public static func error(_ tag: String, _ message: @autoclosure () -> String) {
        write(.error, tag, message)
    }

    /// 启动和切换级别时写一行，不受级别过滤，翻日志时能知道当时是什么级别
    public static func announceLevel() {
        append(level: nil, tag: "LOG", message: "日志级别 = \(level.name)")
    }

    /// 单个文件超过 20MB 就换成 .1 备份（只留一份），避免 debug 级别把磁盘写满
    private static func rotateIfNeeded() {
        let maxBytes: UInt64 = 20 * 1024 * 1024
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
              let size = attrs[.size] as? UInt64, size > maxBytes else { return }
        let backup = logURL.appendingPathExtension("1")
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.moveItem(at: logURL, to: backup)
    }

    private static func write(_ level: LidPopLogLevel, _ tag: String, _ message: () -> String) {
        // 先判级别再拼字符串，error 级别下不白白花掉 hex 拼接的开销
        guard isEnabled(level) else { return }
        append(level: level, tag: tag, message: message())
    }

    private static func append(level: LidPopLogLevel?, tag: String, message: String) {
        lock.lock()
        defer { lock.unlock() }

        let dir = logURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        rotateIfNeeded()

        let levelText = level.map { "[\($0.name.uppercased())] " } ?? ""
        let line = "[\(dateFormatter.string(from: Date()))] \(levelText)[\(tag)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        if FileManager.default.fileExists(atPath: logURL.path),
           let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: logURL, options: .atomic)
        }
    }
}
