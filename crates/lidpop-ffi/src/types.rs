//! UniFFI 导出的数据类型与 `lidpop-core` 模型之间的转换。

use lidpop_core::config::{parse_mac_tail, AppConfig, ProximityConfig};
use lidpop_core::driver::StatePatch;
use lidpop_core::hal::{HalError, PairedDeviceInfo};
use lidpop_core::model::*;
use lidpop_core::store::DeviceBinding;

#[derive(Debug, Clone, thiserror::Error, uniffi::Error)]
pub enum FfiError {
    #[error("Runtime error: {msg}")]
    Runtime { msg: String },
    #[error("Config error: {msg}")]
    Config { msg: String },
    #[error("Device not found: {msg}")]
    DeviceNotFound { msg: String },
    #[error("Multiple paired devices matched: {name}")]
    AmbiguousDevice { name: String },
    #[error("Device is not paired: {name}")]
    DeviceNotPaired { name: String },
    #[error("Device is not connected: {address}")]
    DeviceDisconnected { address: String },
    #[error("Audio output endpoint not found: {hint}")]
    AudioEndpointNotFound { hint: String },
    #[error("Classic Bluetooth connection timed out: {address}")]
    ConnectTimeout { address: String },
    #[error("Channel open timed out (l2cap={is_l2cap})")]
    ChannelTimeoutBusy { is_l2cap: bool },
    #[error("Channel open failed: {msg}")]
    ChannelOpenFailed { msg: String },
    #[error("Native control unavailable: {reason}")]
    NativeControlUnavailable { reason: String },
    #[error("Invalid MAC address: {value}")]
    InvalidMacAddress { value: String },
    #[error("Unsupported operation: {msg}")]
    Unsupported { msg: String },
    #[error("Platform error: {msg}")]
    Platform { msg: String },
}

impl From<HalError> for FfiError {
    fn from(e: HalError) -> Self {
        match e {
            HalError::Unsupported => Self::Unsupported { msg: e.to_string() },
            HalError::DeviceNotFound(m) => Self::DeviceNotFound { msg: m },
            HalError::DeviceDisconnected(address) => Self::DeviceDisconnected { address },
            HalError::AudioEndpointNotFound(hint) => Self::AudioEndpointNotFound { hint },
            HalError::ConnectTimeout(address) => Self::ConnectTimeout { address },
            HalError::ChannelTimeoutBusy { is_l2cap } => Self::ChannelTimeoutBusy { is_l2cap },
            HalError::ChannelOpenFailed(m) => Self::ChannelOpenFailed { msg: m },
            HalError::NativeControlUnavailable(reason) => Self::NativeControlUnavailable { reason },
            HalError::ChannelClosed => Self::Platform { msg: e.to_string() },
            HalError::Platform(msg) => Self::Platform { msg },
        }
    }
}

impl From<FfiError> for HalError {
    fn from(e: FfiError) -> Self {
        match e {
            FfiError::Unsupported { .. } => HalError::Unsupported,
            FfiError::DeviceNotFound { msg } => HalError::DeviceNotFound(msg),
            FfiError::DeviceNotPaired { name } => HalError::DeviceNotFound(name),
            FfiError::DeviceDisconnected { address } => HalError::DeviceDisconnected(address),
            FfiError::AudioEndpointNotFound { hint } => HalError::AudioEndpointNotFound(hint),
            FfiError::ConnectTimeout { address } => HalError::ConnectTimeout(address),
            FfiError::ChannelTimeoutBusy { is_l2cap } => HalError::ChannelTimeoutBusy { is_l2cap },
            FfiError::ChannelOpenFailed { msg } => HalError::ChannelOpenFailed(msg),
            FfiError::NativeControlUnavailable { reason } => {
                HalError::NativeControlUnavailable(reason)
            }
            FfiError::Platform { msg } => HalError::Platform(msg),
            other => HalError::Platform(other.to_string()),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiFormFactor {
    TwsWithCase,
    OverEarSingle,
}

impl From<FormFactor> for FfiFormFactor {
    fn from(v: FormFactor) -> Self {
        match v {
            FormFactor::TwsWithCase => Self::TwsWithCase,
            FormFactor::OverEarSingle => Self::OverEarSingle,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum FfiTransportKind {
    None,
    BleGatt {
        service_uuid: String,
        write_uuid: String,
        notify_uuid: String,
    },
    L2cap {
        psm: u16,
    },
    Rfcomm {
        service_uuid: String,
        fallback_channel: Option<u8>,
    },
}

impl From<TransportKind> for FfiTransportKind {
    fn from(v: TransportKind) -> Self {
        match v {
            TransportKind::None => Self::None,
            TransportKind::BleGatt {
                service_uuid,
                write_uuid,
                notify_uuid,
            } => Self::BleGatt {
                service_uuid,
                write_uuid,
                notify_uuid,
            },
            TransportKind::L2cap { psm } => Self::L2cap { psm },
            TransportKind::Rfcomm {
                service_uuid,
                fallback_channel,
            } => Self::Rfcomm {
                service_uuid,
                fallback_channel,
            },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBatteryInfo {
    pub left: Option<u8>,
    pub right: Option<u8>,
    pub case_box: Option<u8>,
    pub single: Option<u8>,
    pub charging_left: bool,
    pub charging_right: bool,
    pub charging_case: bool,
    pub charging_single: bool,
}

impl From<BatteryInfo> for FfiBatteryInfo {
    fn from(v: BatteryInfo) -> Self {
        Self {
            left: v.left,
            right: v.right,
            case_box: v.case_box,
            single: v.single,
            charging_left: v.charging_left,
            charging_right: v.charging_right,
            charging_case: v.charging_case,
            charging_single: v.charging_single,
        }
    }
}

impl From<FfiBatteryInfo> for BatteryInfo {
    fn from(v: FfiBatteryInfo) -> Self {
        Self {
            left: v.left,
            right: v.right,
            case_box: v.case_box,
            single: v.single,
            charging_left: v.charging_left,
            charging_right: v.charging_right,
            charging_case: v.charging_case,
            charging_single: v.charging_single,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiWearState {
    pub left_in_ear: Option<bool>,
    pub right_in_ear: Option<bool>,
}

impl From<WearState> for FfiWearState {
    fn from(v: WearState) -> Self {
        Self {
            left_in_ear: v.left_in_ear,
            right_in_ear: v.right_in_ear,
        }
    }
}

impl From<FfiWearState> for WearState {
    fn from(v: FfiWearState) -> Self {
        Self {
            left_in_ear: v.left_in_ear,
            right_in_ear: v.right_in_ear,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum FfiAncMode {
    Off,
    NoiseCancellation,
    Transparency,
    Adaptive,
    Custom { name: String },
}

impl From<AncMode> for FfiAncMode {
    fn from(v: AncMode) -> Self {
        match v {
            AncMode::Off => Self::Off,
            AncMode::NoiseCancellation => Self::NoiseCancellation,
            AncMode::Transparency => Self::Transparency,
            AncMode::Adaptive => Self::Adaptive,
            AncMode::Custom(name) => Self::Custom { name },
        }
    }
}

impl From<FfiAncMode> for AncMode {
    fn from(v: FfiAncMode) -> Self {
        match v {
            FfiAncMode::Off => Self::Off,
            FfiAncMode::NoiseCancellation => Self::NoiseCancellation,
            FfiAncMode::Transparency => Self::Transparency,
            FfiAncMode::Adaptive => Self::Adaptive,
            FfiAncMode::Custom { name } => Self::Custom(name),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum FfiLevelControlSpec {
    Discrete { labels: Vec<String> },
    Continuous { min: u8, max: u8, step: u8 },
}

impl From<LevelControlSpec> for FfiLevelControlSpec {
    fn from(v: LevelControlSpec) -> Self {
        match v {
            LevelControlSpec::Discrete { labels } => Self::Discrete { labels },
            LevelControlSpec::Continuous { min, max, step } => Self::Continuous { min, max, step },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiModeCapability {
    pub mode: FfiAncMode,
    pub level: Option<FfiLevelControlSpec>,
    pub sub_toggles: Vec<String>,
}

impl From<ModeCapability> for FfiModeCapability {
    fn from(v: ModeCapability) -> Self {
        Self {
            mode: v.mode.into(),
            level: v.level.map(Into::into),
            sub_toggles: v.sub_toggles,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiNoiseControlCapability {
    pub modes: Vec<FfiModeCapability>,
}

impl From<NoiseControlCapability> for FfiNoiseControlCapability {
    fn from(v: NoiseControlCapability) -> Self {
        Self {
            modes: v.modes.into_iter().map(Into::into).collect(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiNoiseControlState {
    pub mode: FfiAncMode,
    pub level: Option<u8>,
    pub active_toggles: Vec<String>,
}

impl From<NoiseControlState> for FfiNoiseControlState {
    fn from(v: NoiseControlState) -> Self {
        Self {
            mode: v.mode.into(),
            level: v.level,
            active_toggles: v.active_toggles,
        }
    }
}

impl From<FfiNoiseControlState> for NoiseControlState {
    fn from(v: FfiNoiseControlState) -> Self {
        Self {
            mode: v.mode.into(),
            level: v.level,
            active_toggles: v.active_toggles,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiFeatureToggle {
    pub key: String,
    pub label: String,
    pub enabled: bool,
}

impl From<FeatureToggle> for FfiFeatureToggle {
    fn from(v: FeatureToggle) -> Self {
        Self {
            key: v.key,
            label: v.label,
            enabled: v.enabled,
        }
    }
}

impl From<FfiFeatureToggle> for FeatureToggle {
    fn from(v: FfiFeatureToggle) -> Self {
        Self {
            key: v.key,
            label: v.label,
            enabled: v.enabled,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct FfiStatePatch {
    pub battery: Option<FfiBatteryInfo>,
    pub noise_control: Option<FfiNoiseControlState>,
    pub wear: Option<FfiWearState>,
    pub toggles: Option<Vec<FfiFeatureToggle>>,
}

impl From<StatePatch> for FfiStatePatch {
    fn from(v: StatePatch) -> Self {
        Self {
            battery: v.battery.map(Into::into),
            noise_control: v.noise_control.map(Into::into),
            wear: v.wear.map(Into::into),
            toggles: v.toggles.map(|t| t.into_iter().map(Into::into).collect()),
        }
    }
}

impl From<FfiStatePatch> for StatePatch {
    fn from(v: FfiStatePatch) -> Self {
        Self {
            battery: v.battery.map(Into::into),
            noise_control: v.noise_control.map(Into::into),
            wear: v.wear.map(Into::into),
            toggles: v.toggles.map(|t| t.into_iter().map(Into::into).collect()),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiDeviceCapabilities {
    pub form_factor: FfiFormFactor,
    pub has_lid_event: bool,
    pub has_wear_detection: bool,
    pub noise_control: Option<FfiNoiseControlCapability>,
    pub toggles: Vec<String>,
    pub control_transport: FfiTransportKind,
}

impl From<DeviceCapabilities> for FfiDeviceCapabilities {
    fn from(v: DeviceCapabilities) -> Self {
        Self {
            form_factor: v.form_factor.into(),
            has_lid_event: v.has_lid_event,
            has_wear_detection: v.has_wear_detection,
            noise_control: v.noise_control.map(Into::into),
            toggles: v.toggles,
            control_transport: v.control_transport.into(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiConnectionState {
    NearbyAdvertised,
    Connecting,
    Connected,
    Disconnected,
}

impl From<ConnectionState> for FfiConnectionState {
    fn from(v: ConnectionState) -> Self {
        match v {
            ConnectionState::NearbyAdvertised => Self::NearbyAdvertised,
            ConnectionState::Connecting => Self::Connecting,
            ConnectionState::Connected => Self::Connected,
            ConnectionState::Disconnected => Self::Disconnected,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiHeadphoneState {
    pub id: String,
    pub name: String,
    pub brand: String,
    pub model_id: Option<String>,
    pub connection: FfiConnectionState,
    pub rssi: Option<i16>,
    pub lid_open: Option<bool>,
    pub battery: FfiBatteryInfo,
    pub wear: Option<FfiWearState>,
    pub noise_control: Option<FfiNoiseControlState>,
    pub toggles: Vec<FfiFeatureToggle>,
    pub capabilities: FfiDeviceCapabilities,
    pub animation_path: Option<String>,
    pub last_seen_ms: u64,
    pub classic_mac: Option<String>,
    pub connected_host_tail: Option<String>,
}

impl From<HeadphoneState> for FfiHeadphoneState {
    fn from(v: HeadphoneState) -> Self {
        Self {
            id: v.id,
            name: v.name,
            brand: v.brand,
            model_id: v.model_id,
            connection: v.connection.into(),
            rssi: v.rssi,
            lid_open: v.lid_open,
            battery: v.battery.into(),
            wear: v.wear.map(Into::into),
            noise_control: v.noise_control.map(Into::into),
            toggles: v.toggles.into_iter().map(Into::into).collect(),
            capabilities: v.capabilities.into(),
            animation_path: v.animation_path,
            last_seen_ms: v.last_seen_ms,
            classic_mac: v.classic_mac,
            connected_host_tail: v.connected_host_tail.map(hex::encode),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiDismissReason {
    Timeout,
    UserClosed,
    Connected,
    DeviceLeft,
}

impl From<DismissReason> for FfiDismissReason {
    fn from(v: DismissReason) -> Self {
        match v {
            DismissReason::Timeout => Self::Timeout,
            DismissReason::UserClosed => Self::UserClosed,
            DismissReason::Connected => Self::Connected,
            DismissReason::DeviceLeft => Self::DeviceLeft,
        }
    }
}

impl From<FfiDismissReason> for DismissReason {
    fn from(v: FfiDismissReason) -> Self {
        match v {
            FfiDismissReason::Timeout => Self::Timeout,
            FfiDismissReason::UserClosed => Self::UserClosed,
            FfiDismissReason::Connected => Self::Connected,
            FfiDismissReason::DeviceLeft => Self::DeviceLeft,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiRawBlePacketLite {
    pub timestamp_ms: u64,
    pub peripheral_id: String,
    pub rssi: Option<i16>,
}

impl From<RawBlePacketLite> for FfiRawBlePacketLite {
    fn from(v: RawBlePacketLite) -> Self {
        Self {
            timestamp_ms: v.timestamp_ms,
            peripheral_id: v.peripheral_id,
            rssi: v.rssi,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum FfiEngineEvent {
    PopupTriggered {
        device: FfiHeadphoneState,
    },
    DeviceUpdated {
        device: FfiHeadphoneState,
    },
    PopupDismissed {
        device_id: String,
        reason: FfiDismissReason,
    },
    DeviceLost {
        device_id: String,
    },
    /// 控制通道按经典蓝牙 MAC 推送的状态补丁（即使当前无活跃 BLE 轨迹也能直达 UI）
    ControlStateChanged {
        address: String,
        patch: FfiStatePatch,
    },
    DiagnosticPacket {
        raw: FfiRawBlePacketLite,
    },
}

impl From<EngineEvent> for FfiEngineEvent {
    fn from(v: EngineEvent) -> Self {
        match v {
            EngineEvent::PopupTriggered { device } => Self::PopupTriggered {
                device: device.into(),
            },
            EngineEvent::DeviceUpdated { device } => Self::DeviceUpdated {
                device: device.into(),
            },
            EngineEvent::PopupDismissed { device_id, reason } => Self::PopupDismissed {
                device_id,
                reason: reason.into(),
            },
            EngineEvent::DeviceLost { device_id } => Self::DeviceLost { device_id },
            EngineEvent::DiagnosticPacket { raw } => Self::DiagnosticPacket { raw: raw.into() },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiProximityConfig {
    pub fast_trigger_rssi_dbm: i16,
    pub normal_trigger_rssi_dbm: i16,
    pub confirm_window_packets: u8,
    pub confirm_window_max_ms: u32,
    pub popup_auto_dismiss_secs: u32,
    pub cooldown_secs: u32,
    pub absence_reset_secs: u32,
}

impl From<ProximityConfig> for FfiProximityConfig {
    fn from(v: ProximityConfig) -> Self {
        Self {
            fast_trigger_rssi_dbm: v.fast_trigger_rssi_dbm,
            normal_trigger_rssi_dbm: v.normal_trigger_rssi_dbm,
            confirm_window_packets: v.confirm_window_packets,
            confirm_window_max_ms: v.confirm_window_max_ms,
            popup_auto_dismiss_secs: v.popup_auto_dismiss_secs,
            cooldown_secs: v.cooldown_secs,
            absence_reset_secs: v.absence_reset_secs,
        }
    }
}

impl From<FfiProximityConfig> for ProximityConfig {
    fn from(v: FfiProximityConfig) -> Self {
        Self {
            fast_trigger_rssi_dbm: v.fast_trigger_rssi_dbm,
            normal_trigger_rssi_dbm: v.normal_trigger_rssi_dbm,
            confirm_window_packets: v.confirm_window_packets,
            confirm_window_max_ms: v.confirm_window_max_ms,
            popup_auto_dismiss_secs: v.popup_auto_dismiss_secs,
            cooldown_secs: v.cooldown_secs,
            absence_reset_secs: v.absence_reset_secs,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiAppConfig {
    pub proximity: FfiProximityConfig,
    /// 本机蓝牙 MAC 或尾 3 字节字符串（如 "02:00:00:aa:bb:cc"）
    pub local_host_mac: Option<String>,
    pub emit_diagnostic_packets: bool,
}

impl From<AppConfig> for FfiAppConfig {
    fn from(v: AppConfig) -> Self {
        Self {
            proximity: v.proximity.into(),
            local_host_mac: v
                .local_host_mac_tail
                .map(|t| format!("{:02x}:{:02x}:{:02x}", t[0], t[1], t[2])),
            emit_diagnostic_packets: v.emit_diagnostic_packets,
        }
    }
}

impl TryFrom<FfiAppConfig> for AppConfig {
    type Error = FfiError;
    fn try_from(v: FfiAppConfig) -> Result<Self, Self::Error> {
        let local_host_mac_tail = match v.local_host_mac {
            Some(ref s) if !s.trim().is_empty() => Some(
                parse_mac_tail(s)
                    .ok_or_else(|| FfiError::InvalidMacAddress { value: s.clone() })?,
            ),
            _ => None,
        };
        Ok(Self {
            proximity: v.proximity.into(),
            local_host_mac_tail,
            emit_diagnostic_packets: v.emit_diagnostic_packets,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiPairedDevice {
    pub name: String,
    pub address: String,
    pub connected: bool,
    pub vendor_id: Option<u16>,
    pub product_id: Option<u16>,
    pub sdp_uuids: Vec<String>,
}

impl From<PairedDeviceInfo> for FfiPairedDevice {
    fn from(v: PairedDeviceInfo) -> Self {
        Self {
            name: v.name,
            address: v.address,
            connected: v.connected,
            vendor_id: v.vendor_id,
            product_id: v.product_id,
            sdp_uuids: v.sdp_uuids,
        }
    }
}

impl From<FfiPairedDevice> for PairedDeviceInfo {
    fn from(v: FfiPairedDevice) -> Self {
        Self {
            name: v.name,
            address: v.address,
            connected: v.connected,
            vendor_id: v.vendor_id,
            product_id: v.product_id,
            sdp_uuids: v.sdp_uuids,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiDeviceBinding {
    pub device_id: String,
    pub paired_address: String,
    pub paired_name: String,
    pub custom_name: Option<String>,
    pub last_bound_ms: u64,
}

impl From<DeviceBinding> for FfiDeviceBinding {
    fn from(v: DeviceBinding) -> Self {
        Self {
            device_id: v.device_id,
            paired_address: v.paired_address,
            paired_name: v.paired_name,
            custom_name: v.custom_name,
            last_bound_ms: v.last_bound_ms,
        }
    }
}
