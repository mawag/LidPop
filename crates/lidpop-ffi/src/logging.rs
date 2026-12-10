//! 把 Rust 侧的 `log` 日志转给 Swift，统一写进 App 的日志文件。
//!
//! 级别映射：Swift 选 error → 只放行 Warn/Error；info → Info 及以上；debug → 全部。
//! 第三方库（btleplug、tokio 等）只放行 Warn 以上，避免 debug 时被它们的内部日志淹没。

use std::sync::{Arc, OnceLock};

/// 日志级别，和 Swift 侧 `LidPopLogLevel` 一一对应
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiLogLevel {
    Debug,
    Info,
    Error,
}

/// 日志接收端（Swift 侧实现，负责写文件）
#[uniffi::export(with_foreign)]
pub trait FfiLogSink: Send + Sync {
    fn log(&self, level: FfiLogLevel, target: String, message: String);
}

struct ForwardLogger {
    sink: Arc<dyn FfiLogSink>,
}

impl log::Log for ForwardLogger {
    fn enabled(&self, metadata: &log::Metadata) -> bool {
        if metadata.target().starts_with("lidpop") {
            true
        } else {
            metadata.level() <= log::Level::Warn
        }
    }

    fn log(&self, record: &log::Record) {
        if !self.enabled(record.metadata()) {
            return;
        }
        let level = match record.level() {
            log::Level::Error | log::Level::Warn => FfiLogLevel::Error,
            log::Level::Info => FfiLogLevel::Info,
            log::Level::Debug | log::Level::Trace => FfiLogLevel::Debug,
        };
        // 模块路径去掉 crate 前缀，日志里的标签短一点：lidpop_core::engine -> engine
        let target = record
            .target()
            .rsplit("::")
            .next()
            .unwrap_or(record.target())
            .to_string();
        self.sink.log(level, target, record.args().to_string());
    }

    fn flush(&self) {}
}

static INSTALLED: OnceLock<()> = OnceLock::new();

fn to_filter(level: FfiLogLevel) -> log::LevelFilter {
    match level {
        FfiLogLevel::Debug => log::LevelFilter::Debug,
        FfiLogLevel::Info => log::LevelFilter::Info,
        // Warn 也要放行：第三方库把真正的异常记成 warn
        FfiLogLevel::Error => log::LevelFilter::Warn,
    }
}

/// 安装日志转发，只在进程内生效一次；重复调用只更新级别
#[uniffi::export]
pub fn init_logging(sink: Arc<dyn FfiLogSink>, level: FfiLogLevel) {
    if INSTALLED.set(()).is_ok() {
        let _ = log::set_boxed_logger(Box::new(ForwardLogger { sink }));
    }
    log::set_max_level(to_filter(level));
}

/// 运行中切换级别，立即生效。级别低的日志在 Rust 侧就被丢掉，不会白白拼字符串和跨 FFI
#[uniffi::export]
pub fn set_log_level(level: FfiLogLevel) {
    log::set_max_level(to_filter(level));
}
