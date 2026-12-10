//! FFI 平台桥接：将 Swift 实现的 `FfiPlatformHal` 适配为 `lidpop-core::hal::PlatformHal`。

use crate::types::{
    FfiAncMode, FfiBatteryInfo, FfiEngineEvent, FfiError, FfiPairedDevice, FfiStatePatch,
    FfiTransportKind,
};
use lidpop_core::driver::StatePatch;
use lidpop_core::hal::{ChannelCallback, ClassicChannel, HalError, PairedDeviceInfo, PlatformHal};
use lidpop_core::model::{AncMode, BatteryInfo, TransportKind};
use std::sync::Arc;

/// 暴露给 Swift 侧调用的通道回调句柄（避免嵌套 foreign trait）
#[derive(uniffi::Object)]
pub struct FfiChannelCallback {
    inner: Arc<dyn ChannelCallback>,
}

impl FfiChannelCallback {
    pub fn wrap(inner: Arc<dyn ChannelCallback>) -> Arc<Self> {
        Arc::new(Self { inner })
    }
}

#[uniffi::export]
impl FfiChannelCallback {
    pub fn on_data(&self, data: Vec<u8>) {
        self.inner.on_data(data);
    }

    pub fn on_closed(&self) {
        self.inner.on_closed();
    }
}

/// 引擎事件监听回调（Swift 侧实现）
#[uniffi::export(with_foreign)]
pub trait FfiEventListener: Send + Sync {
    fn on_event(&self, event: FfiEngineEvent);
}

/// 平台硬件抽象回调（Swift 侧实现）
#[uniffi::export(with_foreign)]
pub trait FfiPlatformHal: Send + Sync {
    fn list_paired_devices(&self) -> Result<Vec<FfiPairedDevice>, FfiError>;
    fn connect_classic(&self, address: String) -> Result<(), FfiError>;
    fn open_channel(
        &self,
        address: String,
        transport: FfiTransportKind,
        callback: Arc<FfiChannelCallback>,
    ) -> Result<u64, FfiError>;
    fn send_channel(&self, channel_id: u64, data: Vec<u8>) -> Result<(), FfiError>;
    fn close_channel(&self, channel_id: u64) -> Result<(), FfiError>;
    fn set_default_audio_output(&self, device_hint: String) -> Result<(), FfiError>;
    fn query_system_battery(&self, address: String) -> Option<FfiBatteryInfo>;
    fn supports_native_control(&self, transport: FfiTransportKind) -> bool;
    fn set_native_noise_mode(
        &self,
        address: String,
        mode: FfiAncMode,
    ) -> Result<Option<FfiStatePatch>, FfiError>;
    fn set_native_toggle(
        &self,
        address: String,
        key: String,
        enabled: bool,
    ) -> Result<Option<FfiStatePatch>, FfiError>;
    fn query_native_state(&self, address: String) -> Option<FfiStatePatch>;
}

struct FfiClassicChannel {
    hal: Arc<dyn FfiPlatformHal>,
    channel_id: u64,
}

impl ClassicChannel for FfiClassicChannel {
    fn send(&self, data: Vec<u8>) -> Result<(), HalError> {
        self.hal
            .send_channel(self.channel_id, data)
            .map_err(Into::into)
    }

    fn close(&self) -> Result<(), HalError> {
        self.hal.close_channel(self.channel_id).map_err(Into::into)
    }
}

pub struct FfiHalAdapter {
    hal: Arc<dyn FfiPlatformHal>,
}

impl FfiHalAdapter {
    pub fn new(hal: Arc<dyn FfiPlatformHal>) -> Self {
        Self { hal }
    }
}

impl PlatformHal for FfiHalAdapter {
    fn list_paired_devices(&self) -> Result<Vec<PairedDeviceInfo>, HalError> {
        self.hal
            .list_paired_devices()
            .map(|list| list.into_iter().map(Into::into).collect())
            .map_err(Into::into)
    }

    fn connect_classic(&self, address: String) -> Result<(), HalError> {
        self.hal.connect_classic(address).map_err(Into::into)
    }

    fn open_channel(
        &self,
        address: String,
        transport: TransportKind,
        callback: Box<dyn ChannelCallback>,
    ) -> Result<Box<dyn ClassicChannel>, HalError> {
        let cb_handle = FfiChannelCallback::wrap(Arc::from(callback));
        let channel_id = self
            .hal
            .open_channel(address, transport.into(), cb_handle)
            .map_err(HalError::from)?;
        Ok(Box::new(FfiClassicChannel {
            hal: Arc::clone(&self.hal),
            channel_id,
        }))
    }

    fn set_default_audio_output(&self, device_hint: String) -> Result<(), HalError> {
        self.hal
            .set_default_audio_output(device_hint)
            .map_err(Into::into)
    }

    fn query_system_battery(&self, address: String) -> Option<BatteryInfo> {
        self.hal.query_system_battery(address).map(Into::into)
    }

    fn supports_native_control(&self, transport: &TransportKind) -> bool {
        self.hal.supports_native_control(transport.clone().into())
    }

    fn set_native_noise_mode(
        &self,
        address: String,
        mode: AncMode,
    ) -> Result<Option<StatePatch>, HalError> {
        self.hal
            .set_native_noise_mode(address, mode.into())
            .map(|p| p.map(Into::into))
            .map_err(Into::into)
    }

    fn set_native_toggle(
        &self,
        address: String,
        key: String,
        enabled: bool,
    ) -> Result<Option<StatePatch>, HalError> {
        self.hal
            .set_native_toggle(address, key, enabled)
            .map(|p| p.map(Into::into))
            .map_err(Into::into)
    }

    fn query_native_state(&self, address: String) -> Option<StatePatch> {
        self.hal.query_native_state(address).map(Into::into)
    }
}
