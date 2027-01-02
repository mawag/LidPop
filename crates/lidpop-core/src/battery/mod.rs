//! 耳机电池数据采集、会话切分、工况续航分析与长期损耗趋势模块。
//!
//! 全部时间推进与分析均由显式时间戳驱动，不依赖外部日期库或 SQLite，方便跨平台复用与离线单测。

pub mod analyzer;
pub mod store;

use crate::model::{AncMode, BatteryInfo, FormFactor, WearState};
use serde::{Deserialize, Serialize};

pub use analyzer::{
    build_device_summary_metrics, build_report, build_session_timeline, build_timeline,
    classify_sample_profile, compute_live_estimate, extract_sessions, extract_short_fragments,
    merge_sessions, DeviceSummaryMetrics,
};
pub use store::{BatteryStore, BatteryStoreError};

/// 已连接且无状态变化时的低频兜底心跳间隔（5 分钟）
pub const HEARTBEAT_INTERVAL_MS: u64 = 5 * 60 * 1000;
/// 相邻样本间隔超过该阈值即切分会话（12 分钟）
pub const SESSION_MAX_GAP_MS: u64 = 12 * 60 * 1000;
/// 有效放电会话最小时长（20 分钟）
pub const VALID_DISCHARGE_MIN_DURATION_MS: u64 = 20 * 60 * 1000;
/// 有效放电会话最小掉电幅度（5%）
pub const VALID_DISCHARGE_MIN_DROP_PCT: u8 = 5;
/// 原始月度 JSONL 明细保留天数（180 天）
pub const RAW_RETENTION_DAYS: u32 = 180;
/// 建立个人基线所需的最少有效会话数
pub const BASELINE_MIN_SESSIONS: u32 = 5;
/// 建立个人基线所需的最少时间跨度（天）
pub const BASELINE_MIN_SPAN_DAYS: u32 = 7;
/// TWS 双耳均衡度正式评级所需的最少双耳同时有效会话数
pub const BALANCE_MIN_SESSIONS: u32 = 3;
/// 个人基线与近期对比窗口长度（天）
pub const BASELINE_WINDOW_DAYS: u32 = 30;
/// 一天与一周的毫秒数
pub const MS_PER_DAY: u64 = 24 * 60 * 60 * 1000;
pub const MS_PER_WEEK: u64 = 7 * MS_PER_DAY;
/// 短暂停音去抖阈值（3 分钟）：相邻活跃工况间的短暂停音归并入活跃段
pub const PAUSE_DEBOUNCE_MAX_MS: u64 = 3 * 60 * 1000;
/// 会话内短断档标注阈值（6 分钟，避开 5 分钟心跳抖动）
pub const TIMELINE_SHORT_GAP_MS: u64 = 6 * 60 * 1000;
/// 疑似多点连接假待机的最小掉电速率（%/h）与持续时长（20 分钟）
pub const MULTIPOINT_IDLE_MIN_RATE: f64 = 14.0;
pub const MULTIPOINT_IDLE_MIN_DURATION_MS: u64 = 20 * 60 * 1000;
/// 双耳均衡度统计要求的最小双耳同时在耳占比（70%）
pub const EAR_BALANCE_MIN_DUAL_WEAR_RATIO: f64 = 0.70;

/// 电量采集来源
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum BatterySource {
    /// macOS powerd 外设电源（IOPS）
    NativeIops,
    /// macOS IOBluetooth 私有只读属性
    NativeIobt,
    /// 经典蓝牙控制通道（如小米 RCSP 0x0E / 0x02）
    ControlChannel,
    /// BLE 广播包（注意区分 1% 与 10% 精度）
    BleAdv,
    /// 系统休眠/唤醒边界事件
    SystemEvent,
}

/// 电量读数精度
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum BatteryPrecision {
    Exact1Pct,
    Coarse10Pct,
    None,
}

/// 采样事件类型
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum SampleEventKind {
    StateChange,
    Heartbeat,
    SystemSleep,
    SystemWake,
}

/// 音频与降噪使用工况
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub enum UsageProfile {
    CallMic,
    AudioAnc,
    AudioTransparency,
    AudioAdaptive,
    AudioOff,
    ConnectedIdle,
    Mixed,
}

/// 报告查询时间范围
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum BatteryTimeRange {
    Days7,
    Days30,
    Days90,
    All,
}

/// 数据导出格式
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum BatteryExportFormat {
    Csv,
    Json,
}

/// 会话类型
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub enum SessionKind {
    Discharge,
    Charge,
}

/// 左右耳均衡评级
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum EarBalanceSeverity {
    Balanced,
    Mild,
    Noticeable,
}

/// 耗电偏快的一侧
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum FasterDrainSide {
    Balanced,
    Left,
    Right,
}

/// 个人基线趋势状态
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum TrendStatus {
    CollectingBaseline,
    BaselineReady,
    Comparing,
}

/// 趋势置信度等级
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum TrendConfidence {
    Low,
    Medium,
    High,
}

/// 单次会话的因果诊断标签
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub enum SessionDiagnosisTag {
    /// 通话麦克风切入导致斜率陡增
    CallSlopeSpike,
    /// Mac 端无活跃音频但掉电偏高，疑似多点连接其他设备播放
    SuspectedMultipointIdle,
    /// 单耳提前离线或入盒，另一耳继续使用
    SingleEarEarlyOffline,
    /// 高纯净度有效会话
    HighPurity,
}

/// 会话内各工况累计时长
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProfileDuration {
    pub profile: UsageProfile,
    pub minutes: u64,
}

/// 被主列表折叠的极短放电碎片（< 2 分钟）
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BatteryFragment {
    pub start_ms: u64,
    pub end_ms: u64,
    pub duration_ms: u64,
    pub sample_count: u32,
}

/// 会话时间轴内的短断档区间（用于画虚线桥接）
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TimelineGapSpan {
    pub start_ms: u64,
    pub end_ms: u64,
    pub duration_mins: u32,
}

/// 会话时间轴上纯净连续子区间的斜率标注
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TimelineSlopeNote {
    pub start_ms: u64,
    pub end_ms: u64,
    pub mid_ms: u64,
    pub anchor_pct: f64,
    pub profile: UsageProfile,
    pub is_charge: bool,
    pub rate_value: f64,
}

/// 单次会话聚焦的四轨时间轴切片
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct SessionTimelineSlice {
    pub start_ms: u64,
    pub end_ms: u64,
    pub points: Vec<BatteryTimelinePoint>,
    pub gap_spans: Vec<TimelineGapSpan>,
    pub slope_notes: Vec<TimelineSlopeNote>,
}

/// 顶部「此刻状态」实时剩余估算输入
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LiveBatteryInput {
    pub battery: BatteryInfo,
    pub form_factor: FormFactor,
    pub precision: BatteryPrecision,
    pub audio_active: bool,
    pub mic_active: bool,
    pub anc_mode: Option<AncMode>,
}

/// 顶部「此刻状态」实时剩余估算结果
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LiveBatteryEstimate {
    pub live_profile: UsageProfile,
    pub estimated_remaining_mins: Option<u32>,
    pub is_fallback_profile: bool,
    pub call_remaining_mins: Option<u32>,
    pub bottleneck_side: Option<FasterDrainSide>,
    pub case_full_charges_left: Option<f32>,
    pub used_profile: Option<UsageProfile>,
}

/// 原始 JSONL 单行采样记录
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BatterySample {
    pub ts_ms: u64,
    pub event_kind: SampleEventKind,
    pub source: BatterySource,
    pub precision: BatteryPrecision,
    pub connected: bool,
    pub left: Option<u8>,
    pub right: Option<u8>,
    pub case_box: Option<u8>,
    pub single: Option<u8>,
    pub charging_left: bool,
    pub charging_right: bool,
    pub charging_case: bool,
    pub charging_single: bool,
    pub audio_active: bool,
    pub mic_active: bool,
    pub anc_mode: Option<AncMode>,
    pub left_in_ear: Option<bool>,
    pub right_in_ear: Option<bool>,
}

impl BatterySample {
    /// 是否带有至少一个有效电量字段
    pub fn has_battery(&self) -> bool {
        self.left.is_some()
            || self.right.is_some()
            || self.case_box.is_some()
            || self.single.is_some()
    }

    /// 是否属于系统休眠或唤醒边界事件
    pub fn is_system_event(&self) -> bool {
        matches!(
            self.event_kind,
            SampleEventKind::SystemSleep | SampleEventKind::SystemWake
        )
    }

    /// 判断两条样本的业务语义状态是否相同（忽略时间戳、来源、精度微差和事件类型）
    pub fn same_semantic_state(&self, other: &Self) -> bool {
        self.connected == other.connected
            && self.left == other.left
            && self.right == other.right
            && self.case_box == other.case_box
            && self.single == other.single
            && self.charging_left == other.charging_left
            && self.charging_right == other.charging_right
            && self.charging_case == other.charging_case
            && self.charging_single == other.charging_single
            && self.audio_active == other.audio_active
            && self.mic_active == other.mic_active
            && self.anc_mode == other.anc_mode
            && self.left_in_ear == other.left_in_ear
            && self.right_in_ear == other.right_in_ear
    }
}

/// 调用方提交单条观测的输入结构
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BatterySampleInput {
    pub mac: String,
    pub name: String,
    pub brand: String,
    pub model_id: Option<String>,
    pub form_factor: FormFactor,
    pub ts_ms: u64,
    pub source: BatterySource,
    pub precision: BatteryPrecision,
    pub connected: bool,
    pub battery: BatteryInfo,
    pub audio_active: bool,
    pub mic_active: bool,
    pub anc_mode: Option<AncMode>,
    pub wear: Option<WearState>,
}

/// 持久化在 `meta.json` 中的设备元数据
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BatteryDeviceMeta {
    pub mac: String,
    pub name: String,
    pub brand: String,
    pub model_id: Option<String>,
    pub form_factor: FormFactor,
    pub first_seen_ms: u64,
    pub last_seen_ms: u64,
    #[serde(default)]
    pub baseline_reset_ms: Option<u64>,
    #[serde(default)]
    pub excluded_session_starts: Vec<u64>,
}

/// 持久化在 `summary.json` 中的归档会话缓存
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct BatterySummaryCache {
    #[serde(default)]
    pub archived_sessions: Vec<BatterySession>,
}

/// 单次结算后的放电或充电会话
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BatterySession {
    pub start_ms: u64,
    pub end_ms: u64,
    pub duration_ms: u64,
    pub kind: SessionKind,
    pub profile: UsageProfile,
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
    #[serde(default)]
    pub excluded: bool,
    pub sample_count: u32,
    #[serde(default)]
    pub profile_breakdown: Vec<ProfileDuration>,
    #[serde(default)]
    pub diagnosis_tags: Vec<SessionDiagnosisTag>,
    #[serde(default)]
    pub dual_ear_wear_ratio: Option<f64>,
    #[serde(default)]
    pub dominant_profile_ratio: f64,
    #[serde(default)]
    pub case_charge_cost_pct_per_full: Option<f64>,
}

/// 单个工况下的实测续航统计
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ProfileBatteryStat {
    pub profile: UsageProfile,
    pub median_drain_pct_per_hour: f64,
    #[serde(default)]
    pub p25_drain_pct_per_hour: f64,
    #[serde(default)]
    pub p75_drain_pct_per_hour: f64,
    pub estimated_full_hours: f64,
    pub session_count: u32,
    pub total_duration_mins: u64,
}

/// TWS 左右耳耗电均衡度报告
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct EarBalanceReport {
    pub left_drain_pct_per_hour: f64,
    pub right_drain_pct_per_hour: f64,
    pub imbalance_pct: f64,
    pub faster_side: FasterDrainSide,
    pub severity: EarBalanceSeverity,
    pub sample_sessions: u32,
    #[serde(default)]
    pub insufficient_samples: bool,
}

/// 相对个人早期基线的续航趋势报告
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BatteryTrendReport {
    pub status: TrendStatus,
    pub anchor_profile: Option<UsageProfile>,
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
    pub confidence: Option<TrendConfidence>,
    pub recent_session_count: u32,
}

/// 电量时间线绘制点
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BatteryTimelinePoint {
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
    pub anc_mode: Option<AncMode>,
    pub audio_active: bool,
    #[serde(default)]
    pub mic_active: bool,
    #[serde(default)]
    pub left_in_ear: Option<bool>,
    #[serde(default)]
    pub right_in_ear: Option<bool>,
    pub precision: BatteryPrecision,
}

/// 周维度趋势折线点
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct WeeklyTrendPoint {
    pub week_start_ms: u64,
    pub estimated_full_hours: f64,
    pub median_drain_pct_per_hour: f64,
    pub session_count: u32,
}

/// 菜单栏与设备选择器使用的轻量摘要
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BatteryDeviceSummary {
    pub mac: String,
    pub name: String,
    pub brand: String,
    pub model_id: Option<String>,
    pub form_factor: FormFactor,
    pub sample_count: u64,
    pub valid_session_count: u32,
    pub storage_bytes: u64,
    pub primary_profile: Option<UsageProfile>,
    pub primary_estimated_hours: Option<f64>,
    pub balance_severity: Option<EarBalanceSeverity>,
    pub last_seen_ms: u64,
}

/// 完整设备电池分析报告
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BatteryReport {
    pub meta: Option<BatteryDeviceMeta>,
    pub range: BatteryTimeRange,
    pub sample_count: u64,
    pub storage_bytes: u64,
    pub total_valid_sessions: u32,
    pub total_listening_mins: u64,
    pub primary_stat: Option<ProfileBatteryStat>,
    pub profile_stats: Vec<ProfileBatteryStat>,
    pub balance: Option<EarBalanceReport>,
    pub median_charge_rate_pct_per_10min: Option<f64>,
    pub trend: BatteryTrendReport,
    pub timeline: Vec<BatteryTimelinePoint>,
    pub weekly_trend: Vec<WeeklyTrendPoint>,
    /// 按开始时间倒序排列（最新会话在前）
    pub sessions: Vec<BatterySession>,
    /// 实测单次满充双耳所需充电盒电量百分比（无足够实测样本时为 None）
    #[serde(default)]
    pub case_pct_per_full_charge: Option<f64>,
    /// 被主列表折叠的极短碎片（< 2 分钟，按开始时间倒序）
    #[serde(default)]
    pub short_fragments: Vec<BatteryFragment>,
    /// 范围内最后一条已连接且含有效电量的读数（替代整条全量时间线，供离线快照与参考估算使用）
    #[serde(default)]
    pub last_known_point: Option<BatteryTimelinePoint>,
}

// ---------------------------------------------------------------------------
// 零依赖纯整数 UTC 日期与目录名工具
// ---------------------------------------------------------------------------

/// Howard Hinnant `civil_from_days`：从 1970-01-01 起的天数转换为 `(年, 月 1..=12, 日 1..=31)`
fn civil_from_days(days_since_epoch: i64) -> (i32, u32, u32) {
    let z = days_since_epoch + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64; // [0, 146096]
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365; // [0, 399]
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100); // [0, 365]
    let mp = (5 * doy + 2) / 153; // [0, 11]
    let d = doy - (153 * mp + 2) / 5 + 1; // [1, 31]
    let m = if mp < 10 { mp + 3 } else { mp - 9 }; // [1, 12]
    let year = y + if m <= 2 { 1 } else { 0 };
    (year as i32, m as u32, d as u32)
}

/// 从毫秒 Unix 时间戳计算 UTC 年和月 `(year, month 1..=12)`
pub fn year_month_from_ms(ts_ms: u64) -> (i32, u32) {
    let days = (ts_ms / MS_PER_DAY) as i64;
    let (year, month, _) = civil_from_days(days);
    (year, month)
}

/// 将毫秒 Unix 时间戳格式化为 ISO-8601 UTC 字符串，如 `2026-12-22T06:30:00Z`
pub fn format_iso8601_utc(ts_ms: u64) -> String {
    let total_secs = ts_ms / 1000;
    let days = (total_secs / 86_400) as i64;
    let secs_of_day = total_secs % 86_400;
    let hour = secs_of_day / 3600;
    let minute = (secs_of_day % 3600) / 60;
    let second = secs_of_day % 60;
    let (year, month, day) = civil_from_days(days);
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}Z")
}

/// 按周一 00:00:00 UTC 对时间戳归桶（1970-01-01 为周四）
pub fn week_bucket_start_ms(ts_ms: u64) -> u64 {
    let days = (ts_ms / MS_PER_DAY) as i64;
    // 周一=0 .. 周日=6；1970-01-01（days=0）是周四，即 offset=3
    let weekday_from_mon = (days + 3).rem_euclid(7);
    let monday_days = days - weekday_from_mon;
    if monday_days <= 0 {
        0
    } else {
        (monday_days as u64) * MS_PER_DAY
    }
}

/// 将 MAC 地址规范化为仅含小写十六进制字符的目录名（防止路径穿越）
pub fn mac_to_slug(mac: &str) -> String {
    mac.trim()
        .chars()
        .filter(|c| c.is_ascii_hexdigit())
        .map(|c| c.to_ascii_lowercase())
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn utc_公历转换与格式化() {
        assert_eq!(format_iso8601_utc(0), "1970-01-01T00:00:00Z");
        assert_eq!(year_month_from_ms(0), (1970, 1));

        // 2000-02-29T12:34:56Z（世纪闰年）
        let ts_2000 = 951_827_696_000u64;
        assert_eq!(format_iso8601_utc(ts_2000), "2000-02-29T12:34:56Z");
        assert_eq!(year_month_from_ms(ts_2000), (2000, 2));

        // 2024-02-29T00:00:00Z
        let ts_2024 = 1_709_164_800_000u64;
        assert_eq!(format_iso8601_utc(ts_2024), "2024-02-29T00:00:00Z");
        assert_eq!(year_month_from_ms(ts_2024), (2024, 2));

        // 2026-12-22T06:30:00Z
        let ts_2026 = 1_797_921_000_000u64;
        assert_eq!(format_iso8601_utc(ts_2026), "2026-12-22T06:30:00Z");
        assert_eq!(year_month_from_ms(ts_2026), (2026, 12));
    }

    #[test]
    fn 周一归桶与_mac_目录名清理() {
        // 2026-12-22 是周二，应归到 2026-12-21T00:00:00Z（周一）
        let tue = 1_797_921_000_000u64;
        assert_eq!(
            format_iso8601_utc(week_bucket_start_ms(tue)),
            "2026-12-21T00:00:00Z"
        );
        // 2026-12-27 是周日，仍归到 2026-12-21
        let sun = 1_798_329_600_000u64;
        assert_eq!(
            format_iso8601_utc(week_bucket_start_ms(sun)),
            "2026-12-21T00:00:00Z"
        );
        assert_eq!(mac_to_slug("00:BB-43:7C:BA:2B"), "00bb437cba2b");
        assert_eq!(mac_to_slug("../../AA:bb!"), "aabb");
    }
}
