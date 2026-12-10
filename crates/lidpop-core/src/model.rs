//! 数据模型：原始广播记录（抓包用）+ 统一设备模型（见 docs/03 第 5 节）。

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// 一条原始 BLE 广播记录，直接序列化为 JSONL 的一行
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RawBlePacket {
    /// 本机收到该事件时的毫秒级 Unix 时间戳
    pub timestamp_ms: u64,
    /// 触发该记录的事件类型：discovered / updated / manufacturer_data / service_data / services
    pub event_kind: String,
    /// 外设标识（macOS 下是系统生成的 UUID，不是真实 MAC）
    pub peripheral_id: String,
    pub local_name: Option<String>,
    pub rssi: Option<i16>,
    pub tx_power: Option<i16>,
    /// 厂商自定义数据：键为蓝牙 SIG 分配的 Company ID，值为小写 hex
    pub manufacturer_data: BTreeMap<u16, String>,
    /// 服务数据：键为 UUID 字符串，值为小写 hex
    pub service_data: BTreeMap<String, String>,
    pub services: Vec<String>,
}

impl RawBlePacket {
    /// 取出指定 Company ID 的厂商数据原始字节
    pub fn manufacturer_bytes(&self, company_id: u16) -> Option<Vec<u8>> {
        self.manufacturer_data
            .get(&company_id)
            .and_then(|s| hex::decode(s).ok())
    }

    /// 按 UUID 片段（忽略大小写，包含匹配）取服务数据的原始字节
    pub fn service_data_bytes(&self, uuid_part: &str) -> Option<Vec<u8>> {
        let key = uuid_part.to_ascii_lowercase();
        self.service_data
            .iter()
            .find(|(k, _)| k.to_ascii_lowercase().contains(&key))
            .and_then(|(_, v)| hex::decode(v).ok())
    }

    /// 是否带有小米设备的线索：Company ID 0x038F，或服务 UUID 含 fd2d / fe95
    pub fn has_xiaomi_hint(&self) -> bool {
        if self.manufacturer_data.contains_key(&0x038F) {
            return true;
        }
        let hit = |s: &str| {
            let s = s.to_ascii_lowercase();
            s.contains("0000fd2d-") || s.contains("0000fe95-")
        };
        self.service_data.keys().any(|k| hit(k)) || self.services.iter().any(|s| hit(s))
    }
}

// ---------------------------------------------------------------------------
// 统一设备模型
// ---------------------------------------------------------------------------

/// 设备外形，决定 UI 的电量排版
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum FormFactor {
    /// 左 / 右 / 盒三段电量
    TwsWithCase,
    /// 头戴式，单电量
    OverEarSingle,
}

/// 控制通道类型。经典蓝牙一律按字节流对待
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum TransportKind {
    /// 只有广播可读，没有可用的控制通道
    None,
    BleGatt {
        service_uuid: String,
        write_uuid: String,
        notify_uuid: String,
    },
    /// 经典蓝牙 L2CAP（如 Apple AAP，PSM 0x1001）
    L2cap { psm: u16 },
    /// 经典蓝牙 RFCOMM。优先按 service_uuid 做 SDP 查询，失败后回退到 fallback_channel
    Rfcomm {
        service_uuid: String,
        fallback_channel: Option<u8>,
    },
}

/// 电量信息。头戴式只使用 single
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct BatteryInfo {
    pub left: Option<u8>,
    pub right: Option<u8>,
    pub case_box: Option<u8>,
    pub single: Option<u8>,
    pub charging_left: bool,
    pub charging_right: bool,
    pub charging_case: bool,
    pub charging_single: bool,
}

/// 佩戴状态（入耳检测）
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct WearState {
    pub left_in_ear: Option<bool>,
    pub right_in_ear: Option<bool>,
}

/// 标准降噪模式。Custom 兜住厂商独有的预设
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum AncMode {
    Off,
    NoiseCancellation,
    Transparency,
    Adaptive,
    Custom(String),
}

/// 模式下的等级控制形态
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum LevelControlSpec {
    Discrete { labels: Vec<String> },
    Continuous { min: u8, max: u8, step: u8 },
}

/// 某个模式对应的可调项
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModeCapability {
    pub mode: AncMode,
    pub level: Option<LevelControlSpec>,
    pub sub_toggles: Vec<String>,
}

impl ModeCapability {
    /// 只有模式、没有等级和子开关的简单能力
    pub fn simple(mode: AncMode) -> Self {
        Self {
            mode,
            level: None,
            sub_toggles: Vec::new(),
        }
    }
}

/// 降噪能力声明。设备不支持降噪时整个字段为 None
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NoiseControlCapability {
    pub modes: Vec<ModeCapability>,
}

/// 降噪当前状态
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NoiseControlState {
    pub mode: AncMode,
    pub level: Option<u8>,
    pub active_toggles: Vec<String>,
}

/// 与降噪无关的通用开关
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FeatureToggle {
    pub key: String,
    pub label: String,
    pub enabled: bool,
}

/// 设备能力声明。UI 完全依据它渲染，不允许出现品牌分支
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceCapabilities {
    pub form_factor: FormFactor,
    /// 是否能通过广播可靠地判断开盖
    pub has_lid_event: bool,
    pub has_wear_detection: bool,
    pub noise_control: Option<NoiseControlCapability>,
    pub toggles: Vec<String>,
    pub control_transport: TransportKind,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ConnectionState {
    /// 只收到近场广播，尚未建立音频连接
    NearbyAdvertised,
    Connecting,
    Connected,
    Disconnected,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HeadphoneState {
    /// 设备指纹，不依赖会变化的 MAC / peripheral id
    pub id: String,
    pub name: String,
    pub brand: String,
    pub model_id: Option<String>,
    pub connection: ConnectionState,
    pub rssi: Option<i16>,
    pub lid_open: Option<bool>,
    pub battery: BatteryInfo,
    pub wear: Option<WearState>,
    pub noise_control: Option<NoiseControlState>,
    pub toggles: Vec<FeatureToggle>,
    pub capabilities: DeviceCapabilities,
    pub animation_path: Option<String>,
    pub last_seen_ms: u64,
    /// 广播里带出来的经典蓝牙真实 MAC（如 Redmi 的 0xFF00），可精确绑定
    #[serde(default)]
    pub classic_mac: Option<String>,
    /// 耳机当前连接的主机蓝牙地址尾 3 字节（统一为正序）
    #[serde(default)]
    pub connected_host_tail: Option<[u8; 3]>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum DismissReason {
    Timeout,
    UserClosed,
    Connected,
    DeviceLeft,
}

/// 引擎推送给 UI 的统一事件流
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum EngineEvent {
    PopupTriggered {
        device: HeadphoneState,
    },
    DeviceUpdated {
        device: HeadphoneState,
    },
    PopupDismissed {
        device_id: String,
        reason: DismissReason,
    },
    /// 设备离场（超过静默阈值未再收到广播），UI 应移除实时缓存
    DeviceLost {
        device_id: String,
    },
    /// 调试用：原始广播包，供校准界面实时显示 RSSI
    DiagnosticPacket {
        raw: RawBlePacketLite,
    },
}

/// DiagnosticPacket 里带的精简广播信息（RawBlePacket 含 BTreeMap，这里只留校准要用的）
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RawBlePacketLite {
    pub timestamp_ms: u64,
    pub peripheral_id: String,
    pub rssi: Option<i16>,
}

impl From<&RawBlePacket> for RawBlePacketLite {
    fn from(p: &RawBlePacket) -> Self {
        Self {
            timestamp_ms: p.timestamp_ms,
            peripheral_id: p.peripheral_id.clone(),
            rssi: p.rssi,
        }
    }
}
