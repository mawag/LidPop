//! 可配置参数。防抖默认值来自 docs/02 第 4.4 节，调整前必须先确认。

use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

/// 近场防抖参数
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct ProximityConfig {
    /// 强信号阈值，高于它且满足开盖条件时 1 包直接弹窗
    pub fast_trigger_rssi_dbm: i16,
    /// 普通信号阈值，低于它视为不在桌面范围内
    pub normal_trigger_rssi_dbm: i16,
    /// 普通通道需要的广播包数
    pub confirm_window_packets: u8,
    /// 确认窗口最大时长，超时清空
    pub confirm_window_max_ms: u32,
    /// 弹窗自动消失时间
    pub popup_auto_dismiss_secs: u32,
    /// 弹窗结束后的冷却时间
    pub cooldown_secs: u32,
    /// 连续多久收不到广播就视为离场并解锁
    pub absence_reset_secs: u32,
}

impl Default for ProximityConfig {
    fn default() -> Self {
        Self {
            fast_trigger_rssi_dbm: -46,
            normal_trigger_rssi_dbm: -56,
            confirm_window_packets: 3,
            confirm_window_max_ms: 2500,
            popup_auto_dismiss_secs: 6,
            cooldown_secs: 25,
            absence_reset_secs: 7,
        }
    }
}

fn default_battery_collection_enabled() -> bool {
    true
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct AppConfig {
    pub proximity: ProximityConfig,
    /// 本机蓝牙地址尾 3 字节（正序），配置后可判断耳机是否已连在本机
    pub local_host_mac_tail: Option<[u8; 3]>,
    /// 是否向事件流里推送原始广播（校准界面用）
    pub emit_diagnostic_packets: bool,
    /// 是否采集已配对耳机的电池与工况历史数据
    #[serde(default = "default_battery_collection_enabled")]
    pub battery_collection_enabled: bool,
}

impl Default for AppConfig {
    fn default() -> Self {
        Self {
            proximity: ProximityConfig::default(),
            local_host_mac_tail: None,
            emit_diagnostic_packets: false,
            battery_collection_enabled: default_battery_collection_enabled(),
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum ConfigError {
    #[error("Failed to read or write config file: {0}")]
    Io(#[from] std::io::Error),
    #[error("Invalid config file format: {0}")]
    Parse(#[from] serde_json::Error),
}

impl AppConfig {
    /// 文件不存在时返回默认配置；存在但解析失败则报错，不悄悄吞掉
    pub fn load_or_default(path: &Path) -> Result<Self, ConfigError> {
        match std::fs::read_to_string(path) {
            Ok(s) => Ok(serde_json::from_str(&s)?),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Self::default()),
            Err(e) => Err(e.into()),
        }
    }

    pub fn save(&self, path: &Path) -> Result<(), ConfigError> {
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        std::fs::write(path, serde_json::to_string_pretty(self)?)?;
        Ok(())
    }
}

/// 解析 MAC 地址的尾 3 字节，支持 `02:00:00:aa:bb:cc`、`aa-bb-cc`、`aa:bb:cc`
pub fn parse_mac_tail(s: &str) -> Option<[u8; 3]> {
    let parts: Vec<u8> = s
        .split([':', '-'])
        .map(|p| u8::from_str_radix(p.trim(), 16))
        .collect::<Result<_, _>>()
        .ok()?;
    if parts.len() < 3 {
        return None;
    }
    let n = parts.len();
    Some([parts[n - 3], parts[n - 2], parts[n - 1]])
}

/// 默认数据目录：macOS 为 ~/Library/Application Support/LidPop
pub fn default_data_dir() -> PathBuf {
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
    if cfg!(target_os = "macos") {
        PathBuf::from(home).join("Library/Application Support/LidPop")
    } else {
        PathBuf::from(home).join(".config/lidpop")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn 防抖默认值不能变() {
        let c = ProximityConfig::default();
        assert_eq!(c.fast_trigger_rssi_dbm, -46);
        assert_eq!(c.normal_trigger_rssi_dbm, -56);
        assert_eq!(c.confirm_window_packets, 3);
        assert_eq!(c.confirm_window_max_ms, 2500);
        assert_eq!(c.popup_auto_dismiss_secs, 6);
        assert_eq!(c.cooldown_secs, 25);
        assert_eq!(c.absence_reset_secs, 7);
    }

    #[test]
    fn 解析_mac_尾部() {
        assert_eq!(
            parse_mac_tail("02:00:00:aa:bb:cc"),
            Some([0xaa, 0xbb, 0xcc])
        );
        assert_eq!(parse_mac_tail("aa-bb-cc"), Some([0xaa, 0xbb, 0xcc]));
        assert_eq!(parse_mac_tail("zz:00"), None);
        assert_eq!(parse_mac_tail("12:34"), None);
    }

    #[test]
    fn 缺字段时用默认值() {
        let c: AppConfig = serde_json::from_str(r#"{"proximity":{"cooldown_secs":10}}"#).unwrap();
        assert_eq!(c.proximity.cooldown_secs, 10);
        assert_eq!(c.proximity.fast_trigger_rssi_dbm, -46);
        assert!(c.local_host_mac_tail.is_none());
    }
}
