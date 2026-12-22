//! 驱动层（Sans-I/O）：只做「字节 ↔ 语义」转换，不碰 socket、不碰线程。

pub mod aap;
pub mod apple;
pub mod declarative;
pub mod xiaomi_mma;

use crate::model::{
    AncMode, BatteryInfo, DeviceCapabilities, FeatureToggle, NoiseControlState, RawBlePacket,
    WearState,
};

pub use apple::{AppleAapSession, AppleDriver};
pub use declarative::{DeclarativeDriver, DeclarativeManifest};
pub use xiaomi_mma::{XiaomiMmaDriver, XiaomiMmaSession};

/// 一包广播解析出来的近场信息
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AdvertisementInfo {
    /// 设备指纹。同一副耳机的多个 peripheral id 要给出同一个值
    pub device_id: String,
    pub brand: String,
    pub name: String,
    /// 名称是否来自广播/系统明确提供的设备名（true 时防止后续不含名称的包用型号兜底名将其覆写）
    pub has_explicit_name: bool,
    pub model_id: Option<String>,
    /// 能可靠判断开合盖时才给值；不能就是 None
    pub lid_open: Option<bool>,
    /// 疑似开盖/事件计数，原样保留，仅供调试和后续研究
    pub lid_counter: Option<u8>,
    pub battery: BatteryInfo,
    pub wear: Option<WearState>,
    pub capabilities: DeviceCapabilities,
    pub classic_mac: Option<String>,
    /// 耳机当前连接的主机地址尾 3 字节（正序）
    pub connected_host_tail: Option<[u8; 3]>,
    pub rssi: Option<i16>,
    /// 是否为主电量广播源（用于多广播源设备上防止副源旧缓存覆写充电状态）
    pub is_primary_battery_source: bool,
}

/// 控制会话回报的状态变化，None 表示这次没变
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct StatePatch {
    pub battery: Option<BatteryInfo>,
    pub noise_control: Option<NoiseControlState>,
    pub wear: Option<WearState>,
    pub toggles: Option<Vec<FeatureToggle>>,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum DriverError {
    #[error("Control session is not ready (handshake/auth pending)")]
    NotReady,
    #[error("Unsupported device command: {0}")]
    Unsupported(String),
    #[error("Protocol error: {0}")]
    Protocol(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DriverOutput {
    /// 需要写入通道的字节
    Send(Vec<u8>),
    StateChanged(StatePatch),
    /// 会话就绪
    Ready,
    Error(DriverError),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DeviceCommand {
    SetNoiseMode { mode: AncMode, level: Option<u8> },
    SetToggle { key: String, enabled: bool },
    RefreshBattery,
}

/// 广播解析：无连接，输入一包广播，输出识别结果
pub trait AdvertisementParser: Send + Sync {
    fn matches(&self, adv: &RawBlePacket) -> bool;
    fn parse(&self, adv: &RawBlePacket) -> Option<AdvertisementInfo>;
}

/// 控制会话：有连接，驱动内部维护握手 / 鉴权 / 成帧状态
pub trait ControlSession: Send {
    /// 通道建立后调用，返回需要立即发送的字节
    fn on_open(&mut self) -> Vec<DriverOutput>;
    /// 收到一段字节流（可能是半帧或多帧）
    fn on_bytes(&mut self, data: &[u8]) -> Vec<DriverOutput>;
    /// 上层下发设备指令
    fn command(&mut self, cmd: DeviceCommand) -> Vec<DriverOutput>;
}

/// 驱动注册表
pub struct DriverRegistry {
    parsers: Vec<Box<dyn AdvertisementParser>>,
}

impl DriverRegistry {
    pub fn empty() -> Self {
        Self {
            parsers: Vec::new(),
        }
    }

    pub fn with_builtins() -> Self {
        let mut r = Self::empty();
        r.register(Box::new(AppleDriver));
        r.register(Box::new(XiaomiMmaDriver));
        r.register(Box::new(DeclarativeDriver::empty()));
        r
    }

    pub fn register(&mut self, parser: Box<dyn AdvertisementParser>) {
        self.parsers.push(parser);
    }

    /// 依次问各个驱动，第一个认领并解析成功的为准
    pub fn parse_advertisement(&self, adv: &RawBlePacket) -> Option<AdvertisementInfo> {
        self.parsers
            .iter()
            .filter(|p| p.matches(adv))
            .find_map(|p| p.parse(adv))
    }

    /// 按品牌和型号创建控制会话
    pub fn create_session(
        &self,
        brand: &str,
        model_id: Option<&str>,
    ) -> Option<Box<dyn ControlSession>> {
        match brand.to_ascii_lowercase().as_str() {
            "apple" | "beats" => Some(Box::new(AppleAapSession::new())),
            "xiaomi" | "redmi" => Some(Box::new(XiaomiMmaSession::new_random_with_model(model_id))),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn 包(mfr: &[(u16, &str)], svc: &[(&str, &str)]) -> RawBlePacket {
        RawBlePacket {
            timestamp_ms: 0,
            event_kind: "x".into(),
            peripheral_id: "p".into(),
            local_name: None,
            rssi: Some(-50),
            tx_power: None,
            manufacturer_data: mfr.iter().map(|(k, v)| (*k, v.to_string())).collect(),
            service_data: svc
                .iter()
                .map(|(k, v)| (k.to_string(), v.to_string()))
                .collect(),
            services: vec![],
        }
    }

    #[test]
    fn 注册表分发给对应驱动() {
        let r = DriverRegistry::with_builtins();
        let beats = 包(
            &[(
                0x004C,
                "071901172000088007070404550f0faabbcc0000000000905cdbb2",
            )],
            &[],
        );
        assert_eq!(r.parse_advertisement(&beats).unwrap().brand, "apple");
        let redmi = 包(
            &[],
            &[(
                "0000fd2d-0000-1000-8000-00805f9b34fb",
                "010106009005d4adf2057400d0da64066c5017277f800100",
            )],
        );
        assert_eq!(r.parse_advertisement(&redmi).unwrap().brand, "xiaomi");
        assert!(r.parse_advertisement(&包(&[], &[])).is_none());
    }

    #[test]
    fn 按品牌创建会话() {
        let r = DriverRegistry::with_builtins();
        assert!(r.create_session("apple", None).is_some());
        assert!(r.create_session("xiaomi", None).is_some());
        assert!(r.create_session("sony", None).is_none());
    }
}
