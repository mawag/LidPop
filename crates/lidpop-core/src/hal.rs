//! 平台能力抽象（经典蓝牙通道、音频输出、系统电量）。
//!
//! macOS 由 Swift 侧实现并通过 FFI 注入；这里只定义接口，并给一个 Mock 用于单测和 CLI 模拟。

use crate::driver::StatePatch;
use crate::model::{AncMode, BatteryInfo, TransportKind};
use std::sync::{Arc, Mutex};

#[derive(Debug, Clone, thiserror::Error, PartialEq, Eq)]
pub enum HalError {
    #[error("Unsupported capability on this platform")]
    Unsupported,
    #[error("Device not found: {0}")]
    DeviceNotFound(String),
    #[error("Device is not connected: {0}")]
    DeviceDisconnected(String),
    #[error("Audio output endpoint not found: {0}")]
    AudioEndpointNotFound(String),
    #[error("Classic Bluetooth connection timed out: {0}")]
    ConnectTimeout(String),
    #[error("Channel open timed out (l2cap={is_l2cap})")]
    ChannelTimeoutBusy { is_l2cap: bool },
    #[error("Channel open failed: {0}")]
    ChannelOpenFailed(String),
    #[error("Native control unavailable: {0}")]
    NativeControlUnavailable(String),
    #[error("Channel is closed")]
    ChannelClosed,
    #[error("Platform error: {0}")]
    Platform(String),
}

/// 系统已配对的经典蓝牙设备
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairedDeviceInfo {
    pub name: String,
    /// 形如 `02:00:00:44:55:66`
    pub address: String,
    pub connected: bool,
    pub vendor_id: Option<u16>,
    pub product_id: Option<u16>,
    /// 系统缓存的经典蓝牙 SDP 服务 UUID（归一化为小写字符串，不触发空口查询）
    pub sdp_uuids: Vec<String>,
}

impl PairedDeviceInfo {
    /// 判断缓存的经典蓝牙 SDP 记录是否包含小米 RCSP / 小爱 SPP 服务 UUID
    pub fn has_xiaomi_rcsp_sdp(&self) -> bool {
        self.sdp_uuids.iter().any(|u| {
            let low = u.to_ascii_lowercase();
            low.contains("0000fd2d-")
                || low == "0xfd2d"
                || low.contains("00001101-0000-1000-8000-008584d01810")
                || low.contains("df21fe2c")
        })
    }
}

/// 平台提供的经典蓝牙全双工通道（L2CAP 或 RFCOMM）
pub trait ClassicChannel: Send + Sync {
    fn send(&self, data: Vec<u8>) -> Result<(), HalError>;
    fn close(&self) -> Result<(), HalError>;
}

/// 通道收到数据 / 关闭时的回调（Rust 实现，平台侧调用）
pub trait ChannelCallback: Send + Sync {
    fn on_data(&self, data: Vec<u8>);
    fn on_closed(&self);
}

/// 平台能力接口
pub trait PlatformHal: Send + Sync {
    fn list_paired_devices(&self) -> Result<Vec<PairedDeviceInfo>, HalError>;
    fn connect_classic(&self, address: String) -> Result<(), HalError>;
    /// 打开 L2CAP 或 RFCOMM 通道；RFCOMM 优先走 SDP，失败时回退到 TransportKind 里的备用通道号
    fn open_channel(
        &self,
        address: String,
        transport: TransportKind,
        callback: Box<dyn ChannelCallback>,
    ) -> Result<Box<dyn ClassicChannel>, HalError>;
    /// 只能改输出设备，禁止同时切默认输入，否则蓝牙会降级到 HFP/SCO
    fn set_default_audio_output(&self, device_hint: String) -> Result<(), HalError>;
    /// 从系统读取电量。macOS 27 实测拿不到这两副耳机的电量，大概率返回 None
    fn query_system_battery(&self, address: String) -> Option<BatteryInfo>;

    /// 平台原生控制适配：判断某传输协议是否由平台原生路径接管（例如 macOS 上 Apple L2CAP 0x1001）
    fn supports_native_control(&self, _transport: &TransportKind) -> bool {
        false
    }
    /// 通过平台原生接口切换降噪/聆听模式
    fn set_native_noise_mode(
        &self,
        _address: String,
        _mode: AncMode,
    ) -> Result<Option<StatePatch>, HalError> {
        Err(HalError::Unsupported)
    }
    /// 通过平台原生接口设置功能开关（如入耳检测、对话感知）
    fn set_native_toggle(
        &self,
        _address: String,
        _key: String,
        _enabled: bool,
    ) -> Result<Option<StatePatch>, HalError> {
        Err(HalError::Unsupported)
    }
    /// 通过平台原生接口查询设备状态（聆听模式、入耳、电量等）
    fn query_native_state(&self, _address: String) -> Option<StatePatch> {
        None
    }
}

// ---------------------------------------------------------------------------
// Mock 实现
// ---------------------------------------------------------------------------

/// 记录所有写出字节的假通道
#[derive(Clone, Default)]
pub struct MockChannel {
    sent: Arc<Mutex<Vec<Vec<u8>>>>,
    closed: Arc<Mutex<bool>>,
}

impl MockChannel {
    pub fn sent(&self) -> Vec<Vec<u8>> {
        self.sent.lock().unwrap().clone()
    }
    pub fn is_closed(&self) -> bool {
        *self.closed.lock().unwrap()
    }
}

impl ClassicChannel for MockChannel {
    fn send(&self, data: Vec<u8>) -> Result<(), HalError> {
        if self.is_closed() {
            return Err(HalError::ChannelClosed);
        }
        self.sent.lock().unwrap().push(data);
        Ok(())
    }
    fn close(&self) -> Result<(), HalError> {
        *self.closed.lock().unwrap() = true;
        Ok(())
    }
}

/// 假 HAL：配对设备列表可预设，通道打开后可由测试代码模拟对端回包
#[derive(Clone, Default)]
pub struct MockHal {
    pub paired: Arc<Mutex<Vec<PairedDeviceInfo>>>,
    pub channel: MockChannel,
    callback: Arc<Mutex<Option<Arc<dyn ChannelCallback>>>>,
}

impl MockHal {
    pub fn with_paired(devices: Vec<PairedDeviceInfo>) -> Self {
        let h = Self::default();
        *h.paired.lock().unwrap() = devices;
        h
    }

    /// 模拟对端发来一段字节
    pub fn inject_incoming(&self, data: Vec<u8>) {
        if let Some(cb) = self.callback.lock().unwrap().as_ref() {
            cb.on_data(data);
        }
    }
}

struct SharedChannel(MockChannel);

impl ClassicChannel for SharedChannel {
    fn send(&self, data: Vec<u8>) -> Result<(), HalError> {
        self.0.send(data)
    }
    fn close(&self) -> Result<(), HalError> {
        self.0.close()
    }
}

impl PlatformHal for MockHal {
    fn list_paired_devices(&self) -> Result<Vec<PairedDeviceInfo>, HalError> {
        Ok(self.paired.lock().unwrap().clone())
    }
    fn connect_classic(&self, address: String) -> Result<(), HalError> {
        let ok = self
            .paired
            .lock()
            .unwrap()
            .iter()
            .any(|d| d.address == address);
        if ok {
            Ok(())
        } else {
            Err(HalError::DeviceNotFound(address))
        }
    }
    fn open_channel(
        &self,
        address: String,
        _transport: TransportKind,
        callback: Box<dyn ChannelCallback>,
    ) -> Result<Box<dyn ClassicChannel>, HalError> {
        if !self
            .paired
            .lock()
            .unwrap()
            .iter()
            .any(|d| d.address == address)
        {
            return Err(HalError::DeviceNotFound(address));
        }
        *self.callback.lock().unwrap() = Some(Arc::from(callback));
        Ok(Box::new(SharedChannel(self.channel.clone())))
    }
    fn set_default_audio_output(&self, _device_hint: String) -> Result<(), HalError> {
        Ok(())
    }
    fn query_system_battery(&self, _address: String) -> Option<BatteryInfo> {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct Counter(Arc<AtomicUsize>);
    impl ChannelCallback for Counter {
        fn on_data(&self, data: Vec<u8>) {
            self.0.fetch_add(data.len(), Ordering::SeqCst);
        }
        fn on_closed(&self) {}
    }

    fn 样本设备() -> PairedDeviceInfo {
        PairedDeviceInfo {
            name: "Redmi Buds 5 Pro".into(),
            address: "02:00:00:44:55:66".into(),
            connected: true,
            vendor_id: None,
            product_id: None,
            sdp_uuids: vec![],
        }
    }

    #[test]
    fn mock_通道收发() {
        let hal = MockHal::with_paired(vec![样本设备()]);
        let n = Arc::new(AtomicUsize::new(0));
        let ch = hal
            .open_channel(
                "02:00:00:44:55:66".into(),
                TransportKind::Rfcomm {
                    service_uuid: "x".into(),
                    fallback_channel: Some(24),
                },
                Box::new(Counter(n.clone())),
            )
            .unwrap();
        ch.send(vec![1, 2, 3]).unwrap();
        hal.inject_incoming(vec![9, 9]);
        assert_eq!(hal.channel.sent(), vec![vec![1, 2, 3]]);
        assert_eq!(n.load(Ordering::SeqCst), 2);
        ch.close().unwrap();
        assert!(ch.send(vec![0]).is_err());
    }

    #[test]
    fn mock_默认不走原生控制() {
        let hal = MockHal::default();
        assert!(!hal.supports_native_control(&TransportKind::L2cap { psm: 0x1001 }));
        assert!(matches!(
            hal.set_native_noise_mode("00:11:22:33:44:55".into(), AncMode::Off),
            Err(HalError::Unsupported)
        ));
        assert!(matches!(
            hal.set_native_toggle("00:11:22:33:44:55".into(), "ear_detection".into(), true),
            Err(HalError::Unsupported)
        ));
        assert!(hal.query_native_state("00:11:22:33:44:55".into()).is_none());
    }

    #[test]
    fn mock_未配对设备打不开() {
        let hal = MockHal::default();
        let r = hal.open_channel(
            "aa:bb:cc:dd:ee:ff".into(),
            TransportKind::None,
            Box::new(Counter(Arc::new(AtomicUsize::new(0)))),
        );
        assert!(matches!(r, Err(HalError::DeviceNotFound(_))));
    }
}
