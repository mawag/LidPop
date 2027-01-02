//! UniFFI 导出的数据类型与 `lidpop-core` 模型之间的转换。

use lidpop_core::battery::{
    BatteryDeviceMeta, BatteryDeviceSummary, BatteryExportFormat, BatteryFragment,
    BatteryPrecision, BatteryReport, BatterySampleInput, BatterySession, BatterySource,
    BatteryTimeRange, BatteryTimelinePoint, BatteryTrendReport, EarBalanceReport,
    EarBalanceSeverity, FasterDrainSide, LiveBatteryEstimate, LiveBatteryInput, ProfileBatteryStat,
    ProfileDuration, SampleEventKind, SessionDiagnosisTag, SessionKind, SessionTimelineSlice,
    TimelineGapSpan, TimelineSlopeNote, TrendConfidence, TrendStatus, UsageProfile,
    WeeklyTrendPoint,
};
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

impl From<FfiFormFactor> for FormFactor {
    fn from(v: FfiFormFactor) -> Self {
        match v {
            FfiFormFactor::TwsWithCase => Self::TwsWithCase,
            FfiFormFactor::OverEarSingle => Self::OverEarSingle,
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
    pub battery_collection_enabled: bool,
}

impl From<AppConfig> for FfiAppConfig {
    fn from(v: AppConfig) -> Self {
        Self {
            proximity: v.proximity.into(),
            local_host_mac: v
                .local_host_mac_tail
                .map(|t| format!("{:02x}:{:02x}:{:02x}", t[0], t[1], t[2])),
            emit_diagnostic_packets: v.emit_diagnostic_packets,
            battery_collection_enabled: v.battery_collection_enabled,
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
            battery_collection_enabled: v.battery_collection_enabled,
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

// ---------------------------------------------------------------------------
// 电池数据采集与分析 FFI 类型
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiBatterySource {
    NativeIops,
    NativeIobt,
    ControlChannel,
    BleAdv,
    SystemEvent,
}

impl From<FfiBatterySource> for BatterySource {
    fn from(v: FfiBatterySource) -> Self {
        match v {
            FfiBatterySource::NativeIops => Self::NativeIops,
            FfiBatterySource::NativeIobt => Self::NativeIobt,
            FfiBatterySource::ControlChannel => Self::ControlChannel,
            FfiBatterySource::BleAdv => Self::BleAdv,
            FfiBatterySource::SystemEvent => Self::SystemEvent,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiBatteryPrecision {
    Exact1Pct,
    Coarse10Pct,
    None,
}

impl From<BatteryPrecision> for FfiBatteryPrecision {
    fn from(v: BatteryPrecision) -> Self {
        match v {
            BatteryPrecision::Exact1Pct => Self::Exact1Pct,
            BatteryPrecision::Coarse10Pct => Self::Coarse10Pct,
            BatteryPrecision::None => Self::None,
        }
    }
}

impl From<FfiBatteryPrecision> for BatteryPrecision {
    fn from(v: FfiBatteryPrecision) -> Self {
        match v {
            FfiBatteryPrecision::Exact1Pct => Self::Exact1Pct,
            FfiBatteryPrecision::Coarse10Pct => Self::Coarse10Pct,
            FfiBatteryPrecision::None => Self::None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSampleEventKind {
    StateChange,
    Heartbeat,
    SystemSleep,
    SystemWake,
}

impl From<FfiSampleEventKind> for SampleEventKind {
    fn from(v: FfiSampleEventKind) -> Self {
        match v {
            FfiSampleEventKind::StateChange => Self::StateChange,
            FfiSampleEventKind::Heartbeat => Self::Heartbeat,
            FfiSampleEventKind::SystemSleep => Self::SystemSleep,
            FfiSampleEventKind::SystemWake => Self::SystemWake,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiUsageProfile {
    CallMic,
    AudioAnc,
    AudioTransparency,
    AudioAdaptive,
    AudioOff,
    ConnectedIdle,
    Mixed,
}

impl From<UsageProfile> for FfiUsageProfile {
    fn from(v: UsageProfile) -> Self {
        match v {
            UsageProfile::CallMic => Self::CallMic,
            UsageProfile::AudioAnc => Self::AudioAnc,
            UsageProfile::AudioTransparency => Self::AudioTransparency,
            UsageProfile::AudioAdaptive => Self::AudioAdaptive,
            UsageProfile::AudioOff => Self::AudioOff,
            UsageProfile::ConnectedIdle => Self::ConnectedIdle,
            UsageProfile::Mixed => Self::Mixed,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiBatteryTimeRange {
    Days7,
    Days30,
    Days90,
    All,
}

impl From<BatteryTimeRange> for FfiBatteryTimeRange {
    fn from(v: BatteryTimeRange) -> Self {
        match v {
            BatteryTimeRange::Days7 => Self::Days7,
            BatteryTimeRange::Days30 => Self::Days30,
            BatteryTimeRange::Days90 => Self::Days90,
            BatteryTimeRange::All => Self::All,
        }
    }
}

impl From<FfiBatteryTimeRange> for BatteryTimeRange {
    fn from(v: FfiBatteryTimeRange) -> Self {
        match v {
            FfiBatteryTimeRange::Days7 => Self::Days7,
            FfiBatteryTimeRange::Days30 => Self::Days30,
            FfiBatteryTimeRange::Days90 => Self::Days90,
            FfiBatteryTimeRange::All => Self::All,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiBatteryExportFormat {
    Csv,
    Json,
}

impl From<FfiBatteryExportFormat> for BatteryExportFormat {
    fn from(v: FfiBatteryExportFormat) -> Self {
        match v {
            FfiBatteryExportFormat::Csv => Self::Csv,
            FfiBatteryExportFormat::Json => Self::Json,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSessionKind {
    Discharge,
    Charge,
}

impl From<SessionKind> for FfiSessionKind {
    fn from(v: SessionKind) -> Self {
        match v {
            SessionKind::Discharge => Self::Discharge,
            SessionKind::Charge => Self::Charge,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiEarBalanceSeverity {
    Balanced,
    Mild,
    Noticeable,
}

impl From<EarBalanceSeverity> for FfiEarBalanceSeverity {
    fn from(v: EarBalanceSeverity) -> Self {
        match v {
            EarBalanceSeverity::Balanced => Self::Balanced,
            EarBalanceSeverity::Mild => Self::Mild,
            EarBalanceSeverity::Noticeable => Self::Noticeable,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiFasterDrainSide {
    Balanced,
    Left,
    Right,
}

impl From<FasterDrainSide> for FfiFasterDrainSide {
    fn from(v: FasterDrainSide) -> Self {
        match v {
            FasterDrainSide::Balanced => Self::Balanced,
            FasterDrainSide::Left => Self::Left,
            FasterDrainSide::Right => Self::Right,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiTrendStatus {
    CollectingBaseline,
    BaselineReady,
    Comparing,
}

impl From<TrendStatus> for FfiTrendStatus {
    fn from(v: TrendStatus) -> Self {
        match v {
            TrendStatus::CollectingBaseline => Self::CollectingBaseline,
            TrendStatus::BaselineReady => Self::BaselineReady,
            TrendStatus::Comparing => Self::Comparing,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiTrendConfidence {
    Low,
    Medium,
    High,
}

impl From<TrendConfidence> for FfiTrendConfidence {
    fn from(v: TrendConfidence) -> Self {
        match v {
            TrendConfidence::Low => Self::Low,
            TrendConfidence::Medium => Self::Medium,
            TrendConfidence::High => Self::High,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSessionDiagnosisTag {
    CallSlopeSpike,
    SuspectedMultipointIdle,
    SingleEarEarlyOffline,
    HighPurity,
}

impl From<SessionDiagnosisTag> for FfiSessionDiagnosisTag {
    fn from(v: SessionDiagnosisTag) -> Self {
        match v {
            SessionDiagnosisTag::CallSlopeSpike => Self::CallSlopeSpike,
            SessionDiagnosisTag::SuspectedMultipointIdle => Self::SuspectedMultipointIdle,
            SessionDiagnosisTag::SingleEarEarlyOffline => Self::SingleEarEarlyOffline,
            SessionDiagnosisTag::HighPurity => Self::HighPurity,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiProfileDuration {
    pub profile: FfiUsageProfile,
    pub minutes: u64,
}

impl From<ProfileDuration> for FfiProfileDuration {
    fn from(v: ProfileDuration) -> Self {
        Self {
            profile: v.profile.into(),
            minutes: v.minutes,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBatteryFragment {
    pub start_ms: u64,
    pub end_ms: u64,
    pub duration_ms: u64,
    pub sample_count: u32,
}

impl From<BatteryFragment> for FfiBatteryFragment {
    fn from(v: BatteryFragment) -> Self {
        Self {
            start_ms: v.start_ms,
            end_ms: v.end_ms,
            duration_ms: v.duration_ms,
            sample_count: v.sample_count,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiTimelineGapSpan {
    pub start_ms: u64,
    pub end_ms: u64,
    pub duration_mins: u32,
}

impl From<TimelineGapSpan> for FfiTimelineGapSpan {
    fn from(v: TimelineGapSpan) -> Self {
        Self {
            start_ms: v.start_ms,
            end_ms: v.end_ms,
            duration_mins: v.duration_mins,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiTimelineSlopeNote {
    pub start_ms: u64,
    pub end_ms: u64,
    pub mid_ms: u64,
    pub anchor_pct: f64,
    pub profile: FfiUsageProfile,
    pub is_charge: bool,
    pub rate_value: f64,
}

impl From<TimelineSlopeNote> for FfiTimelineSlopeNote {
    fn from(v: TimelineSlopeNote) -> Self {
        Self {
            start_ms: v.start_ms,
            end_ms: v.end_ms,
            mid_ms: v.mid_ms,
            anchor_pct: v.anchor_pct,
            profile: v.profile.into(),
            is_charge: v.is_charge,
            rate_value: v.rate_value,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiSessionTimelineSlice {
    pub start_ms: u64,
    pub end_ms: u64,
    pub points: Vec<FfiBatteryTimelinePoint>,
    pub gap_spans: Vec<FfiTimelineGapSpan>,
    pub slope_notes: Vec<FfiTimelineSlopeNote>,
}

impl From<SessionTimelineSlice> for FfiSessionTimelineSlice {
    fn from(v: SessionTimelineSlice) -> Self {
        Self {
            start_ms: v.start_ms,
            end_ms: v.end_ms,
            points: v.points.into_iter().map(Into::into).collect(),
            gap_spans: v.gap_spans.into_iter().map(Into::into).collect(),
            slope_notes: v.slope_notes.into_iter().map(Into::into).collect(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiLiveBatteryInput {
    pub battery: FfiBatteryInfo,
    pub form_factor: FfiFormFactor,
    pub precision: FfiBatteryPrecision,
    pub audio_active: bool,
    pub mic_active: bool,
    pub anc_mode: Option<FfiAncMode>,
}

impl From<FfiLiveBatteryInput> for LiveBatteryInput {
    fn from(v: FfiLiveBatteryInput) -> Self {
        Self {
            battery: v.battery.into(),
            form_factor: v.form_factor.into(),
            precision: v.precision.into(),
            audio_active: v.audio_active,
            mic_active: v.mic_active,
            anc_mode: v.anc_mode.map(Into::into),
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiLiveBatteryEstimate {
    pub live_profile: FfiUsageProfile,
    pub estimated_remaining_mins: Option<u32>,
    pub is_fallback_profile: bool,
    pub call_remaining_mins: Option<u32>,
    pub bottleneck_side: Option<FfiFasterDrainSide>,
    pub case_full_charges_left: Option<f32>,
    pub used_profile: Option<FfiUsageProfile>,
}

impl From<LiveBatteryEstimate> for FfiLiveBatteryEstimate {
    fn from(v: LiveBatteryEstimate) -> Self {
        Self {
            live_profile: v.live_profile.into(),
            estimated_remaining_mins: v.estimated_remaining_mins,
            is_fallback_profile: v.is_fallback_profile,
            call_remaining_mins: v.call_remaining_mins,
            bottleneck_side: v.bottleneck_side.map(Into::into),
            case_full_charges_left: v.case_full_charges_left,
            used_profile: v.used_profile.map(Into::into),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBatterySampleInput {
    pub mac: String,
    pub name: String,
    pub brand: String,
    pub model_id: Option<String>,
    pub form_factor: FfiFormFactor,
    pub ts_ms: u64,
    pub source: FfiBatterySource,
    pub precision: FfiBatteryPrecision,
    pub connected: bool,
    pub battery: FfiBatteryInfo,
    pub audio_active: bool,
    pub mic_active: bool,
    pub anc_mode: Option<FfiAncMode>,
    pub wear: Option<FfiWearState>,
}

impl From<FfiBatterySampleInput> for BatterySampleInput {
    fn from(v: FfiBatterySampleInput) -> Self {
        Self {
            mac: v.mac,
            name: v.name,
            brand: v.brand,
            model_id: v.model_id,
            form_factor: v.form_factor.into(),
            ts_ms: v.ts_ms,
            source: v.source.into(),
            precision: v.precision.into(),
            connected: v.connected,
            battery: v.battery.into(),
            audio_active: v.audio_active,
            mic_active: v.mic_active,
            anc_mode: v.anc_mode.map(Into::into),
            wear: v.wear.map(Into::into),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBatteryDeviceMeta {
    pub mac: String,
    pub name: String,
    pub brand: String,
    pub model_id: Option<String>,
    pub form_factor: FfiFormFactor,
    pub first_seen_ms: u64,
    pub last_seen_ms: u64,
    pub baseline_reset_ms: Option<u64>,
    pub excluded_session_starts: Vec<u64>,
}

impl From<BatteryDeviceMeta> for FfiBatteryDeviceMeta {
    fn from(v: BatteryDeviceMeta) -> Self {
        Self {
            mac: v.mac,
            name: v.name,
            brand: v.brand,
            model_id: v.model_id,
            form_factor: v.form_factor.into(),
            first_seen_ms: v.first_seen_ms,
            last_seen_ms: v.last_seen_ms,
            baseline_reset_ms: v.baseline_reset_ms,
            excluded_session_starts: v.excluded_session_starts,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiBatterySession {
    pub start_ms: u64,
    pub end_ms: u64,
    pub duration_ms: u64,
    pub kind: FfiSessionKind,
    pub profile: FfiUsageProfile,
    pub start_left: Option<u8>,
    pub start_right: Option<u8>,
    pub start_case_box: Option<u8>,
    pub start_single: Option<u8>,
    pub end_left: Option<u8>,
    pub end_right: Option<u8>,
    pub end_case_box: Option<u8>,
    pub end_single: Option<u8>,
    pub drop_left: Option<u8>,
    pub drop_right: Option<u8>,
    pub drop_single: Option<u8>,
    pub gain_left: Option<u8>,
    pub gain_right: Option<u8>,
    pub gain_single: Option<u8>,
    pub drain_rate_pct_per_hour: Option<f64>,
    pub left_drain_rate: Option<f64>,
    pub right_drain_rate: Option<f64>,
    pub charge_rate_pct_per_10min: Option<f64>,
    pub is_valid: bool,
    pub excluded: bool,
    pub sample_count: u32,
    pub profile_breakdown: Vec<FfiProfileDuration>,
    pub diagnosis_tags: Vec<FfiSessionDiagnosisTag>,
    pub dual_ear_wear_ratio: Option<f64>,
    pub dominant_profile_ratio: f64,
    pub case_charge_cost_pct_per_full: Option<f64>,
}

impl From<BatterySession> for FfiBatterySession {
    fn from(v: BatterySession) -> Self {
        Self {
            start_ms: v.start_ms,
            end_ms: v.end_ms,
            duration_ms: v.duration_ms,
            kind: v.kind.into(),
            profile: v.profile.into(),
            start_left: v.start_left,
            start_right: v.start_right,
            start_case_box: v.start_case_box,
            start_single: v.start_single,
            end_left: v.end_left,
            end_right: v.end_right,
            end_case_box: v.end_case_box,
            end_single: v.end_single,
            drop_left: v.drop_left,
            drop_right: v.drop_right,
            drop_single: v.drop_single,
            gain_left: v.gain_left,
            gain_right: v.gain_right,
            gain_single: v.gain_single,
            drain_rate_pct_per_hour: v.drain_rate_pct_per_hour,
            left_drain_rate: v.left_drain_rate,
            right_drain_rate: v.right_drain_rate,
            charge_rate_pct_per_10min: v.charge_rate_pct_per_10min,
            is_valid: v.is_valid,
            excluded: v.excluded,
            sample_count: v.sample_count,
            profile_breakdown: v.profile_breakdown.into_iter().map(Into::into).collect(),
            diagnosis_tags: v.diagnosis_tags.into_iter().map(Into::into).collect(),
            dual_ear_wear_ratio: v.dual_ear_wear_ratio,
            dominant_profile_ratio: v.dominant_profile_ratio,
            case_charge_cost_pct_per_full: v.case_charge_cost_pct_per_full,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiProfileBatteryStat {
    pub profile: FfiUsageProfile,
    pub median_drain_pct_per_hour: f64,
    pub p25_drain_pct_per_hour: f64,
    pub p75_drain_pct_per_hour: f64,
    pub estimated_full_hours: f64,
    pub session_count: u32,
    pub total_duration_mins: u64,
}

impl From<ProfileBatteryStat> for FfiProfileBatteryStat {
    fn from(v: ProfileBatteryStat) -> Self {
        Self {
            profile: v.profile.into(),
            median_drain_pct_per_hour: v.median_drain_pct_per_hour,
            p25_drain_pct_per_hour: v.p25_drain_pct_per_hour,
            p75_drain_pct_per_hour: v.p75_drain_pct_per_hour,
            estimated_full_hours: v.estimated_full_hours,
            session_count: v.session_count,
            total_duration_mins: v.total_duration_mins,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiEarBalanceReport {
    pub left_drain_pct_per_hour: f64,
    pub right_drain_pct_per_hour: f64,
    pub imbalance_pct: f64,
    pub faster_side: FfiFasterDrainSide,
    pub severity: FfiEarBalanceSeverity,
    pub sample_sessions: u32,
    pub insufficient_samples: bool,
}

impl From<EarBalanceReport> for FfiEarBalanceReport {
    fn from(v: EarBalanceReport) -> Self {
        Self {
            left_drain_pct_per_hour: v.left_drain_pct_per_hour,
            right_drain_pct_per_hour: v.right_drain_pct_per_hour,
            imbalance_pct: v.imbalance_pct,
            faster_side: v.faster_side.into(),
            severity: v.severity.into(),
            sample_sessions: v.sample_sessions,
            insufficient_samples: v.insufficient_samples,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiBatteryTrendReport {
    pub status: FfiTrendStatus,
    pub anchor_profile: Option<FfiUsageProfile>,
    pub current_sessions: u32,
    pub required_sessions: u32,
    pub current_span_days: u32,
    pub required_span_days: u32,
    pub baseline_started_ms: Option<u64>,
    pub baseline_drain_pct_per_hour: Option<f64>,
    pub baseline_estimated_hours: Option<f64>,
    pub recent_drain_pct_per_hour: Option<f64>,
    pub recent_estimated_hours: Option<f64>,
    pub retention_pct: Option<f64>,
    pub confidence: Option<FfiTrendConfidence>,
    pub recent_session_count: u32,
}

impl From<BatteryTrendReport> for FfiBatteryTrendReport {
    fn from(v: BatteryTrendReport) -> Self {
        Self {
            status: v.status.into(),
            anchor_profile: v.anchor_profile.map(Into::into),
            current_sessions: v.current_sessions,
            required_sessions: v.required_sessions,
            current_span_days: v.current_span_days,
            required_span_days: v.required_span_days,
            baseline_started_ms: v.baseline_started_ms,
            baseline_drain_pct_per_hour: v.baseline_drain_pct_per_hour,
            baseline_estimated_hours: v.baseline_estimated_hours,
            recent_drain_pct_per_hour: v.recent_drain_pct_per_hour,
            recent_estimated_hours: v.recent_estimated_hours,
            retention_pct: v.retention_pct,
            confidence: v.confidence.map(Into::into),
            recent_session_count: v.recent_session_count,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiBatteryTimelinePoint {
    pub ts_ms: u64,
    pub segment_id: u32,
    pub left: Option<u8>,
    pub right: Option<u8>,
    pub case_box: Option<u8>,
    pub single: Option<u8>,
    pub charging_left: bool,
    pub charging_right: bool,
    pub charging_case: bool,
    pub charging_single: bool,
    pub anc_mode: Option<FfiAncMode>,
    pub audio_active: bool,
    pub mic_active: bool,
    pub left_in_ear: Option<bool>,
    pub right_in_ear: Option<bool>,
    pub precision: FfiBatteryPrecision,
}

impl From<BatteryTimelinePoint> for FfiBatteryTimelinePoint {
    fn from(v: BatteryTimelinePoint) -> Self {
        Self {
            ts_ms: v.ts_ms,
            segment_id: v.segment_id,
            left: v.left,
            right: v.right,
            case_box: v.case_box,
            single: v.single,
            charging_left: v.charging_left,
            charging_right: v.charging_right,
            charging_case: v.charging_case,
            charging_single: v.charging_single,
            anc_mode: v.anc_mode.map(Into::into),
            audio_active: v.audio_active,
            mic_active: v.mic_active,
            left_in_ear: v.left_in_ear,
            right_in_ear: v.right_in_ear,
            precision: v.precision.into(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiWeeklyTrendPoint {
    pub week_start_ms: u64,
    pub estimated_full_hours: f64,
    pub median_drain_pct_per_hour: f64,
    pub session_count: u32,
}

impl From<WeeklyTrendPoint> for FfiWeeklyTrendPoint {
    fn from(v: WeeklyTrendPoint) -> Self {
        Self {
            week_start_ms: v.week_start_ms,
            estimated_full_hours: v.estimated_full_hours,
            median_drain_pct_per_hour: v.median_drain_pct_per_hour,
            session_count: v.session_count,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiBatteryDeviceSummary {
    pub mac: String,
    pub name: String,
    pub brand: String,
    pub model_id: Option<String>,
    pub form_factor: FfiFormFactor,
    pub sample_count: u64,
    pub valid_session_count: u32,
    pub storage_bytes: u64,
    pub primary_profile: Option<FfiUsageProfile>,
    pub primary_estimated_hours: Option<f64>,
    pub balance_severity: Option<FfiEarBalanceSeverity>,
    pub last_seen_ms: u64,
}

impl From<BatteryDeviceSummary> for FfiBatteryDeviceSummary {
    fn from(v: BatteryDeviceSummary) -> Self {
        Self {
            mac: v.mac,
            name: v.name,
            brand: v.brand,
            model_id: v.model_id,
            form_factor: v.form_factor.into(),
            sample_count: v.sample_count,
            valid_session_count: v.valid_session_count,
            storage_bytes: v.storage_bytes,
            primary_profile: v.primary_profile.map(Into::into),
            primary_estimated_hours: v.primary_estimated_hours,
            balance_severity: v.balance_severity.map(Into::into),
            last_seen_ms: v.last_seen_ms,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiBatteryReport {
    pub meta: Option<FfiBatteryDeviceMeta>,
    pub range: FfiBatteryTimeRange,
    pub sample_count: u64,
    pub storage_bytes: u64,
    pub total_valid_sessions: u32,
    pub total_listening_mins: u64,
    pub primary_stat: Option<FfiProfileBatteryStat>,
    pub profile_stats: Vec<FfiProfileBatteryStat>,
    pub balance: Option<FfiEarBalanceReport>,
    pub median_charge_rate_pct_per_10min: Option<f64>,
    pub trend: FfiBatteryTrendReport,
    pub timeline: Vec<FfiBatteryTimelinePoint>,
    pub weekly_trend: Vec<FfiWeeklyTrendPoint>,
    pub sessions: Vec<FfiBatterySession>,
    pub case_pct_per_full_charge: Option<f64>,
    pub short_fragments: Vec<FfiBatteryFragment>,
    pub last_known_point: Option<FfiBatteryTimelinePoint>,
}

impl From<BatteryReport> for FfiBatteryReport {
    fn from(v: BatteryReport) -> Self {
        Self {
            meta: v.meta.map(Into::into),
            range: v.range.into(),
            sample_count: v.sample_count,
            storage_bytes: v.storage_bytes,
            total_valid_sessions: v.total_valid_sessions,
            total_listening_mins: v.total_listening_mins,
            primary_stat: v.primary_stat.map(Into::into),
            profile_stats: v.profile_stats.into_iter().map(Into::into).collect(),
            balance: v.balance.map(Into::into),
            median_charge_rate_pct_per_10min: v.median_charge_rate_pct_per_10min,
            trend: v.trend.into(),
            timeline: v.timeline.into_iter().map(Into::into).collect(),
            weekly_trend: v.weekly_trend.into_iter().map(Into::into).collect(),
            sessions: v.sessions.into_iter().map(Into::into).collect(),
            case_pct_per_full_charge: v.case_pct_per_full_charge,
            short_fragments: v.short_fragments.into_iter().map(Into::into).collect(),
            last_known_point: v.last_known_point.map(Into::into),
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiBatteryReportWithLive {
    pub report: FfiBatteryReport,
    pub live_estimate: Option<FfiLiveBatteryEstimate>,
}
