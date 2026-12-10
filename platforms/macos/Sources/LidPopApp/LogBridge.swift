import Foundation
import HalBridge
import LidPopFFI

/// Rust 侧日志的接收端：把引擎、扫描器、运行时的 `log` 输出写进同一个日志文件
final class FfiLogSinkBridge: FfiLogSink {
    func log(level: FfiLogLevel, target: String, message: String) {
        // 标签统一加 core. 前缀，一眼能和 Swift 侧日志区分
        let tag = "core.\(target)"
        switch level {
        case .debug: LidPopLogger.debug(tag, message)
        case .info: LidPopLogger.info(tag, message)
        case .error: LidPopLogger.error(tag, message)
        }
    }
}

extension LidPopLogLevel {
    var ffiLevel: FfiLogLevel {
        switch self {
        case .debug: return .debug
        case .info: return .info
        case .error: return .error
        }
    }
}

enum LogBridge {
    /// 启动时调用一次：安装 Rust 日志转发，并让之后的级别切换同步到 Rust 侧
    static func install() {
        initLogging(sink: FfiLogSinkBridge(), level: LidPopLogger.level.ffiLevel)
        LidPopLogger.onLevelChange = { level in
            setLogLevel(level: level.ffiLevel)
        }
    }
}
