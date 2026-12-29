//! 电池会话切分、工况归类、双耳均衡度与个人基线趋势分析（纯函数，无 I/O）。

use super::{
    week_bucket_start_ms, BatteryDeviceMeta, BatteryPrecision, BatteryReport, BatterySample,
    BatterySession, BatteryTimeRange, BatteryTimelinePoint, BatteryTrendReport, EarBalanceReport,
    EarBalanceSeverity, FasterDrainSide, ProfileBatteryStat, SessionKind, TrendConfidence,
    TrendStatus, UsageProfile, WeeklyTrendPoint, BASELINE_MIN_SESSIONS, BASELINE_MIN_SPAN_DAYS,
    BASELINE_WINDOW_DAYS, MS_PER_DAY, SESSION_MAX_GAP_MS, VALID_DISCHARGE_MIN_DROP_PCT,
    VALID_DISCHARGE_MIN_DURATION_MS,
};
use crate::model::{AncMode, FormFactor};
use std::collections::{BTreeMap, BTreeSet};

/// 允许的电量小幅回弹（防止传感器 1% 抖动误切放电段）
const MAX_BATTERY_REBOUND_PCT: u8 = 2;
/// 合理放电速率上下界（%/h），超出视为异常脏样本
const MIN_VALID_DRAIN_RATE: f64 = 0.5;
const MAX_VALID_DRAIN_RATE: f64 = 80.0;
/// 充电会话有效门槛：至少 5 分钟且至少充入 5%
const VALID_CHARGE_MIN_DURATION_MS: u64 = 5 * 60 * 1000;
const VALID_CHARGE_MIN_GAIN_PCT: u8 = 5;
/// 会话列表保留的最短放电时长（2 分钟，过滤 0 分钟与极短抖动碎片）
const MIN_VISIBLE_DISCHARGE_MS: u64 = 2 * 60 * 1000;
/// 计算小时掉电速率所需的最短连续子区间时长（5 分钟，防止短时掉 1% 算出极端速率）
const MIN_RATE_SPAN_MS: u64 = 5 * 60 * 1000;
/// 充电速率合理上限（每 10 分钟最多充入 100%）
const MAX_VALID_CHARGE_RATE_PER_10MIN: f64 = 100.0;
/// 时间线非充电态触发切段的单步异常回升 / 断崖下跌阈值（%）
const TIMELINE_MAX_UNCHARGED_RISE_PCT: u8 = 5;
const TIMELINE_MAX_UNCHARGED_DROP_PCT: u8 = 15;
/// 主导工况时间占比门槛（80%）
const DOMINANT_PROFILE_SHARE: f64 = 0.80;
/// 趋势对比所需的最少总跨度（天）与独立样本数
const COMPARE_MIN_TOTAL_SPAN_DAYS: u32 = 21;
const COMPARE_MIN_RECENT_SESSIONS: usize = 3;
/// 单张电量时间线默认最大点数
pub const DEFAULT_TIMELINE_MAX_POINTS: usize = 480;

/// 按麦克风、音频播放状态和降噪模式归类单条样本的使用工况
pub fn classify_sample_profile(sample: &BatterySample) -> UsageProfile {
    if sample.mic_active {
        return UsageProfile::CallMic;
    }
    if sample.audio_active {
        return match sample.anc_mode.as_ref() {
            Some(AncMode::NoiseCancellation) | Some(AncMode::Custom(_)) => UsageProfile::AudioAnc,
            Some(AncMode::Transparency) => UsageProfile::AudioTransparency,
            Some(AncMode::Adaptive) => UsageProfile::AudioAdaptive,
            Some(AncMode::Off) | None => UsageProfile::AudioOff,
        };
    }
    UsageProfile::ConnectedIdle
}

/// 根据时间加权计算会话主导工况；没有单一工况占比 ≥ 80% 时返回 `Mixed`
fn dominant_profile(points: &[&BatterySample]) -> UsageProfile {
    if points.is_empty() {
        return UsageProfile::ConnectedIdle;
    }
    if points.len() == 1 {
        return classify_sample_profile(points[0]);
    }
    let mut durations: BTreeMap<UsageProfile, u64> = BTreeMap::new();
    let mut total_ms: u64 = 0;
    for pair in points.windows(2) {
        let dt = pair[1].ts_ms.saturating_sub(pair[0].ts_ms);
        if dt == 0 {
            continue;
        }
        let prof = classify_sample_profile(pair[0]);
        *durations.entry(prof).or_insert(0) += dt;
        total_ms += dt;
    }
    if total_ms == 0 {
        return classify_sample_profile(points[0]);
    }
    if let Some((prof, dur)) = durations.into_iter().max_by_key(|(_, d)| *d) {
        if (dur as f64) / (total_ms as f64) >= DOMINANT_PROFILE_SHARE {
            return prof;
        }
    }
    UsageProfile::Mixed
}

fn median(values: &mut [f64]) -> Option<f64> {
    if values.is_empty() {
        return None;
    }
    values.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let mid = values.len() / 2;
    if values.len() % 2 == 1 {
        Some(values[mid])
    } else {
        Some((values[mid - 1] + values[mid]) / 2.0)
    }
}

/// 检查单条样本在指定形态下是否属于「正在非充电放电」
fn has_active_discharge(sample: &BatterySample, form_factor: FormFactor) -> bool {
    if sample.precision != BatteryPrecision::Exact1Pct
        || !sample.connected
        || sample.is_system_event()
    {
        return false;
    }
    match form_factor {
        FormFactor::OverEarSingle => sample.single.is_some() && !sample.charging_single,
        FormFactor::TwsWithCase => {
            (sample.left.is_some() && !sample.charging_left)
                || (sample.right.is_some() && !sample.charging_right)
        }
    }
}

/// 检查单条样本在指定形态下是否属于「正在充电」
fn has_active_charge(sample: &BatterySample, form_factor: FormFactor) -> bool {
    if sample.precision != BatteryPrecision::Exact1Pct || sample.is_system_event() {
        return false;
    }
    match form_factor {
        FormFactor::OverEarSingle => sample.single.is_some() && sample.charging_single,
        FormFactor::TwsWithCase => {
            (sample.left.is_some() && sample.charging_left)
                || (sample.right.is_some() && sample.charging_right)
        }
    }
}

/// 判断相邻两点间跟踪中放电路是否出现异常回升（超过 +2%）
fn has_discharge_rebound(
    prev: &BatterySample,
    cur: &BatterySample,
    form_factor: FormFactor,
) -> bool {
    let rebounded = |p: Option<u8>, c: Option<u8>, p_chg: bool, c_chg: bool| -> bool {
        if p_chg || c_chg {
            return false;
        }
        matches!((p, c), (Some(pv), Some(cv)) if cv > pv.saturating_add(MAX_BATTERY_REBOUND_PCT))
    };
    match form_factor {
        FormFactor::OverEarSingle => rebounded(
            prev.single,
            cur.single,
            prev.charging_single,
            cur.charging_single,
        ),
        FormFactor::TwsWithCase => {
            rebounded(prev.left, cur.left, prev.charging_left, cur.charging_left)
                || rebounded(
                    prev.right,
                    cur.right,
                    prev.charging_right,
                    cur.charging_right,
                )
        }
    }
}

/// 单耳在放电会话内最长非充电连续子区间的结算结果
struct EarDischargeSpan {
    start_val: u8,
    end_val: u8,
    drop: u8,
    rate: Option<f64>,
}

/// 在 TWS 放电段内，提取某一耳最长的非充电连续读数子区间并结算掉电幅度与速率
fn compute_ear_discharge_rate(
    points: &[&BatterySample],
    get_val: impl Fn(&BatterySample) -> Option<u8>,
    is_charging: impl Fn(&BatterySample) -> bool,
) -> Option<EarDischargeSpan> {
    let mut best_span: Option<(u64, u8, u8)> = None;
    let mut cur_start: Option<(u64, u8)> = None;
    let mut cur_last: Option<(u64, u8)> = None;

    for &p in points {
        if is_charging(p) {
            if let (Some((st, sv)), Some((et, ev))) = (cur_start.take(), cur_last.take()) {
                let dur = et.saturating_sub(st);
                if dur > 0 && best_span.map(|b| dur > b.0).unwrap_or(true) {
                    best_span = Some((dur, sv, ev));
                }
            }
            continue;
        }
        if let Some(v) = get_val(p) {
            if cur_start.is_none() {
                cur_start = Some((p.ts_ms, v));
            }
            cur_last = Some((p.ts_ms, v));
        }
    }
    if let (Some((st, sv)), Some((et, ev))) = (cur_start, cur_last) {
        let dur = et.saturating_sub(st);
        if dur > 0 && best_span.map(|b| dur > b.0).unwrap_or(true) {
            best_span = Some((dur, sv, ev));
        }
    }

    let (dur_ms, start_val, end_val) = best_span?;
    let drop = start_val.saturating_sub(end_val);
    let rate = if dur_ms >= MIN_RATE_SPAN_MS {
        let hours = (dur_ms as f64) / 3_600_000.0;
        let r = (drop as f64) / hours;
        (hours > 0.0 && r > MIN_VALID_DRAIN_RATE && r <= MAX_VALID_DRAIN_RATE).then_some(r)
    } else {
        None
    };
    Some(EarDischargeSpan {
        start_val,
        end_val,
        drop,
        rate,
    })
}

fn finalize_discharge(
    points: &[&BatterySample],
    form_factor: FormFactor,
    excluded_starts: &BTreeSet<u64>,
) -> Option<BatterySession> {
    if points.len() < 2 {
        return None;
    }
    let first = points[0];
    let last = points[points.len() - 1];
    let duration_ms = last.ts_ms.saturating_sub(first.ts_ms);
    // 过滤极短噪声碎片，避免界面出现 0 分钟或几秒钟的无效会话
    if duration_ms < MIN_VISIBLE_DISCHARGE_MS {
        return None;
    }

    let (
        start_left,
        end_left,
        start_right,
        end_right,
        start_single,
        end_single,
        drop_left,
        drop_right,
        drop_single,
        left_rate,
        right_rate,
        drain_rate,
        effective_drop,
    ) = match form_factor {
        FormFactor::OverEarSingle => {
            let single_span =
                compute_ear_discharge_rate(points, |p| p.single, |p| p.charging_single);
            let d_opt = single_span.as_ref().map(|s| s.drop);
            let r_opt = single_span
                .as_ref()
                .and_then(|s| s.rate)
                .filter(|_| duration_ms >= MIN_RATE_SPAN_MS);
            (
                first.left,
                last.left,
                first.right,
                last.right,
                single_span.as_ref().map(|s| s.start_val).or(first.single),
                single_span.as_ref().map(|s| s.end_val).or(last.single),
                None,
                None,
                d_opt,
                None,
                None,
                r_opt,
                d_opt.unwrap_or(0),
            )
        }
        FormFactor::TwsWithCase => {
            let left_span = compute_ear_discharge_rate(points, |p| p.left, |p| p.charging_left);
            let right_span = compute_ear_discharge_rate(points, |p| p.right, |p| p.charging_right);
            let dl = left_span.as_ref().map(|s| s.drop);
            let dr = right_span.as_ref().map(|s| s.drop);
            let rl = left_span
                .as_ref()
                .and_then(|s| s.rate)
                .filter(|_| duration_ms >= MIN_RATE_SPAN_MS);
            let rr = right_span
                .as_ref()
                .and_then(|s| s.rate)
                .filter(|_| duration_ms >= MIN_RATE_SPAN_MS);
            let combined_rate = if duration_ms >= MIN_RATE_SPAN_MS {
                match (rl, rr) {
                    (Some(a), Some(b)) => Some((a + b) / 2.0),
                    (Some(a), None) => Some(a),
                    (None, Some(b)) => Some(b),
                    (None, None) => None,
                }
                .filter(|&r| r > MIN_VALID_DRAIN_RATE && r <= MAX_VALID_DRAIN_RATE)
            } else {
                None
            };
            let eff_drop = dl.unwrap_or(0).max(dr.unwrap_or(0));
            (
                left_span.as_ref().map(|s| s.start_val).or(first.left),
                left_span.as_ref().map(|s| s.end_val).or(last.left),
                right_span.as_ref().map(|s| s.start_val).or(first.right),
                right_span.as_ref().map(|s| s.end_val).or(last.right),
                first.single,
                last.single,
                dl,
                dr,
                None,
                rl,
                rr,
                combined_rate,
                eff_drop,
            )
        }
    };

    let rate_valid = drain_rate
        .map(|r| r > MIN_VALID_DRAIN_RATE && r <= MAX_VALID_DRAIN_RATE)
        .unwrap_or(false);
    let is_valid = duration_ms >= VALID_DISCHARGE_MIN_DURATION_MS
        && effective_drop >= VALID_DISCHARGE_MIN_DROP_PCT
        && rate_valid;

    Some(BatterySession {
        start_ms: first.ts_ms,
        end_ms: last.ts_ms,
        duration_ms,
        kind: SessionKind::Discharge,
        profile: dominant_profile(points),
        start_left,
        start_right,
        start_case_box: first.case_box,
        start_single,
        end_left,
        end_right,
        end_case_box: last.case_box,
        end_single,
        drop_left,
        drop_right,
        drop_single,
        gain_left: None,
        gain_right: None,
        gain_single: None,
        drain_rate_pct_per_hour: drain_rate,
        left_drain_rate: left_rate,
        right_drain_rate: right_rate,
        charge_rate_pct_per_10min: None,
        is_valid,
        excluded: excluded_starts.contains(&first.ts_ms),
        sample_count: points.len() as u32,
    })
}

fn gain_between(vals: impl Iterator<Item = Option<u8>>) -> Option<u8> {
    let mut iter = vals.flatten();
    let s = iter.next()?;
    let e = iter.last().unwrap_or(s);
    Some(e.saturating_sub(s))
}

fn finalize_charge(
    points: &[&BatterySample],
    form_factor: FormFactor,
    excluded_starts: &BTreeSet<u64>,
) -> Option<BatterySession> {
    if points.len() < 2 {
        return None;
    }
    let first = points[0];
    let last = points[points.len() - 1];
    let duration_ms = last.ts_ms.saturating_sub(first.ts_ms);
    if duration_ms < 60_000 {
        return None;
    }

    let (gain_left, gain_right, gain_single, max_gain) = match form_factor {
        FormFactor::OverEarSingle => {
            let g = gain_between(points.iter().map(|p| p.single));
            (None, None, g, g.unwrap_or(0))
        }
        FormFactor::TwsWithCase => {
            let gl = gain_between(points.iter().map(|p| p.left));
            let gr = gain_between(points.iter().map(|p| p.right));
            let mg = gl.unwrap_or(0).max(gr.unwrap_or(0));
            (gl, gr, None, mg)
        }
    };

    let mins = (duration_ms as f64) / 60_000.0;
    let rate_per_10min =
        if duration_ms >= VALID_CHARGE_MIN_DURATION_MS && mins > 0.0 && max_gain > 0 {
            let r = (max_gain as f64) / (mins / 10.0);
            (r <= MAX_VALID_CHARGE_RATE_PER_10MIN).then_some(r)
        } else {
            None
        };
    let is_valid = duration_ms >= VALID_CHARGE_MIN_DURATION_MS
        && max_gain >= VALID_CHARGE_MIN_GAIN_PCT
        && rate_per_10min.is_some();

    Some(BatterySession {
        start_ms: first.ts_ms,
        end_ms: last.ts_ms,
        duration_ms,
        kind: SessionKind::Charge,
        profile: dominant_profile(points),
        start_left: first.left,
        start_right: first.right,
        start_case_box: first.case_box,
        start_single: first.single,
        end_left: last.left,
        end_right: last.right,
        end_case_box: last.case_box,
        end_single: last.single,
        drop_left: None,
        drop_right: None,
        drop_single: None,
        gain_left,
        gain_right,
        gain_single,
        drain_rate_pct_per_hour: None,
        left_drain_rate: None,
        right_drain_rate: None,
        charge_rate_pct_per_10min: rate_per_10min,
        is_valid,
        excluded: excluded_starts.contains(&first.ts_ms),
        sample_count: points.len() as u32,
    })
}

/// 从原始采样流切分放电与充电会话（自动跳过粗粒度 10% 广播点）
pub fn extract_sessions(
    samples: &[BatterySample],
    form_factor: FormFactor,
    excluded_starts: &[u64],
) -> Vec<BatterySession> {
    if samples.is_empty() {
        return Vec::new();
    }
    let mut sorted: Vec<&BatterySample> = samples.iter().collect();
    sorted.sort_by_key(|s| s.ts_ms);
    let excluded_set: BTreeSet<u64> = excluded_starts.iter().copied().collect();

    let mut sessions = Vec::new();
    let mut dis_buf: Vec<&BatterySample> = Vec::new();
    let mut chg_buf: Vec<&BatterySample> = Vec::new();

    let flush_dis = |buf: &mut Vec<&BatterySample>, out: &mut Vec<BatterySession>| {
        if let Some(s) = finalize_discharge(buf, form_factor, &excluded_set) {
            out.push(s);
        }
        buf.clear();
    };
    let flush_chg = |buf: &mut Vec<&BatterySample>, out: &mut Vec<BatterySession>| {
        if let Some(s) = finalize_charge(buf, form_factor, &excluded_set) {
            out.push(s);
        }
        buf.clear();
    };

    for sample in sorted {
        // 系统休眠/唤醒强行切段
        if sample.is_system_event() {
            flush_dis(&mut dis_buf, &mut sessions);
            flush_chg(&mut chg_buf, &mut sessions);
            continue;
        }
        // 忽略粗粒度 10% 样本，不污染精确会话，也不强行打断连续 1% 流（除非断连）
        if sample.precision == BatteryPrecision::Coarse10Pct && sample.connected {
            continue;
        }

        // 放电会话状态机
        if has_active_discharge(sample, form_factor) {
            let should_cut = dis_buf.last().is_some_and(|prev| {
                sample.ts_ms.saturating_sub(prev.ts_ms) > SESSION_MAX_GAP_MS
                    || has_discharge_rebound(prev, sample, form_factor)
            });
            if should_cut {
                flush_dis(&mut dis_buf, &mut sessions);
            }
            dis_buf.push(sample);
        } else {
            flush_dis(&mut dis_buf, &mut sessions);
        }

        // 充电会话状态机
        if has_active_charge(sample, form_factor) {
            let should_cut = chg_buf
                .last()
                .is_some_and(|prev| sample.ts_ms.saturating_sub(prev.ts_ms) > SESSION_MAX_GAP_MS);
            if should_cut {
                flush_chg(&mut chg_buf, &mut sessions);
            }
            chg_buf.push(sample);
        } else {
            flush_chg(&mut chg_buf, &mut sessions);
        }
    }

    flush_dis(&mut dis_buf, &mut sessions);
    flush_chg(&mut chg_buf, &mut sessions);
    sessions.sort_by_key(|s| (s.start_ms, s.kind));
    sessions
}

/// 合并归档会话与近期重新计算的会话（以 `(start_ms, kind)` 去重，新算的优先）
pub fn merge_sessions(
    archived: &[BatterySession],
    recent: &[BatterySession],
    excluded_starts: &[u64],
) -> Vec<BatterySession> {
    let excluded_set: BTreeSet<u64> = excluded_starts.iter().copied().collect();
    let mut map: BTreeMap<(u64, SessionKind), BatterySession> = BTreeMap::new();
    for s in archived {
        map.insert((s.start_ms, s.kind), s.clone());
    }
    for s in recent {
        map.insert((s.start_ms, s.kind), s.clone());
    }
    let mut merged: Vec<BatterySession> = map.into_values().collect();
    for s in &mut merged {
        s.excluded = excluded_set.contains(&s.start_ms);
    }
    merged.sort_by_key(|s| (s.start_ms, s.kind));
    merged
}

/// 判断相邻两条时间线样本之间是否应切开线段（避免跨断连/充放电切换/异常突跳拉出垂直刺线）
fn should_split_timeline(prev: &BatterySample, cur: &BatterySample) -> bool {
    if cur.ts_ms.saturating_sub(prev.ts_ms) > SESSION_MAX_GAP_MS {
        return true;
    }
    if cur.precision != prev.precision {
        return true;
    }
    if cur.charging_left != prev.charging_left
        || cur.charging_right != prev.charging_right
        || cur.charging_single != prev.charging_single
    {
        return true;
    }
    let has_jump = |p: Option<u8>, c: Option<u8>, p_chg: bool, c_chg: bool| -> bool {
        if p_chg || c_chg {
            return false;
        }
        matches!((p, c), (Some(pv), Some(cv))
            if cv > pv.saturating_add(TIMELINE_MAX_UNCHARGED_RISE_PCT)
                || pv > cv.saturating_add(TIMELINE_MAX_UNCHARGED_DROP_PCT))
    };
    has_jump(prev.left, cur.left, prev.charging_left, cur.charging_left)
        || has_jump(
            prev.right,
            cur.right,
            prev.charging_right,
            cur.charging_right,
        )
        || has_jump(
            prev.single,
            cur.single,
            prev.charging_single,
            cur.charging_single,
        )
}

/// 生成供 Swift Charts 渲染的时间线序列（跨断连/休眠/充放电切换/异常突跳自动递增 `segment_id` 并保端点抽稀）
pub fn build_timeline(
    samples: &[BatterySample],
    range_start_ms: u64,
    max_points: usize,
) -> Vec<BatteryTimelinePoint> {
    let mut sorted: Vec<&BatterySample> = samples
        .iter()
        .filter(|s| s.ts_ms >= range_start_ms)
        .collect();
    sorted.sort_by_key(|s| s.ts_ms);

    let mut points = Vec::new();
    let mut segment_id: u32 = 0;
    let mut prev_sample: Option<&BatterySample> = None;
    let mut need_new_seg = false;

    for s in sorted {
        if s.is_system_event() || !s.connected || !s.has_battery() {
            if prev_sample.is_some() {
                need_new_seg = true;
            }
            continue;
        }
        if let Some(prev) = prev_sample {
            if need_new_seg || should_split_timeline(prev, s) {
                segment_id = segment_id.saturating_add(1);
            }
        }
        need_new_seg = false;
        prev_sample = Some(s);
        points.push(BatteryTimelinePoint {
            ts_ms: s.ts_ms,
            segment_id,
            left: s.left,
            right: s.right,
            case_box: s.case_box,
            single: s.single,
            charging_left: s.charging_left,
            charging_right: s.charging_right,
            charging_case: s.charging_case,
            charging_single: s.charging_single,
            anc_mode: s.anc_mode.clone(),
            audio_active: s.audio_active,
            precision: s.precision,
        });
    }

    downsample_preserving_segments(points, max_points.max(2))
}

/// 超过最大点数时均匀抽稀，强制保留每段首尾点避免断线形状失真
fn downsample_preserving_segments(
    points: Vec<BatteryTimelinePoint>,
    max_points: usize,
) -> Vec<BatteryTimelinePoint> {
    if points.len() <= max_points {
        return points;
    }
    let total = points.len();
    let step = (total as f64) / (max_points as f64);
    let mut keep = vec![false; total];
    for i in 0..max_points {
        let idx = ((i as f64) * step).floor() as usize;
        if idx < total {
            keep[idx] = true;
        }
    }
    for i in 0..total {
        let is_seg_start = i == 0 || points[i].segment_id != points[i - 1].segment_id;
        let is_seg_end = i + 1 == total || points[i].segment_id != points[i + 1].segment_id;
        if is_seg_start || is_seg_end {
            keep[i] = true;
        }
    }
    points
        .into_iter()
        .enumerate()
        .filter_map(|(i, p)| keep[i].then_some(p))
        .collect()
}

fn range_start_ms_for(range: BatteryTimeRange, now_ms: u64) -> u64 {
    match range {
        BatteryTimeRange::Days7 => now_ms.saturating_sub(7 * MS_PER_DAY),
        BatteryTimeRange::Days30 => now_ms.saturating_sub(30 * MS_PER_DAY),
        BatteryTimeRange::Days90 => now_ms.saturating_sub(90 * MS_PER_DAY),
        BatteryTimeRange::All => 0,
    }
}

/// 从一组有效放电会话计算各工况统计并挑选主力工况
fn compute_profile_stats(
    sessions: &[&BatterySession],
) -> (Vec<ProfileBatteryStat>, Option<ProfileBatteryStat>) {
    let mut by_profile: BTreeMap<UsageProfile, Vec<&BatterySession>> = BTreeMap::new();
    for &s in sessions {
        by_profile.entry(s.profile).or_default().push(s);
    }

    let mut stats = Vec::new();
    for (profile, group) in by_profile {
        let mut rates: Vec<f64> = group
            .iter()
            .filter_map(|s| s.drain_rate_pct_per_hour)
            .collect();
        let Some(med_rate) = median(&mut rates) else {
            continue;
        };
        if med_rate <= 0.0 {
            continue;
        }
        let total_ms: u64 = group.iter().map(|s| s.duration_ms).sum();
        stats.push(ProfileBatteryStat {
            profile,
            median_drain_pct_per_hour: med_rate,
            estimated_full_hours: 100.0 / med_rate,
            session_count: group.len() as u32,
            total_duration_mins: total_ms / 60_000,
        });
    }

    // 优先展示有效次数最多、且时长最长的工况
    stats.sort_by(|a, b| {
        b.session_count
            .cmp(&a.session_count)
            .then_with(|| b.total_duration_mins.cmp(&a.total_duration_mins))
    });

    let primary = stats
        .iter()
        .find(|s| s.profile != UsageProfile::ConnectedIdle)
        .cloned()
        .or_else(|| stats.first().cloned());

    (stats, primary)
}

/// 计算 TWS 双耳均衡度报告（仅消费左右耳同时有效放电的会话）
fn compute_ear_balance(sessions: &[&BatterySession]) -> Option<EarBalanceReport> {
    let mut left_rates = Vec::new();
    let mut right_rates = Vec::new();
    let mut count = 0u32;

    for s in sessions {
        if let (Some(lr), Some(rr)) = (s.left_drain_rate, s.right_drain_rate) {
            if lr > MIN_VALID_DRAIN_RATE
                && lr <= MAX_VALID_DRAIN_RATE
                && rr > MIN_VALID_DRAIN_RATE
                && rr <= MAX_VALID_DRAIN_RATE
            {
                left_rates.push(lr);
                right_rates.push(rr);
                count += 1;
            }
        }
    }

    if count == 0 {
        return None;
    }
    let med_l = median(&mut left_rates)?;
    let med_r = median(&mut right_rates)?;
    let max_r = med_l.max(med_r);
    if max_r <= 0.0 {
        return None;
    }
    let imbalance_pct = ((med_l - med_r).abs() / max_r * 100.0).clamp(0.0, 100.0);
    let (severity, faster_side) = if imbalance_pct < 10.0 {
        (EarBalanceSeverity::Balanced, FasterDrainSide::Balanced)
    } else {
        let side = if med_l > med_r {
            FasterDrainSide::Left
        } else {
            FasterDrainSide::Right
        };
        let sev = if imbalance_pct < 20.0 {
            EarBalanceSeverity::Mild
        } else {
            EarBalanceSeverity::Noticeable
        };
        (sev, side)
    };

    Some(EarBalanceReport {
        left_drain_pct_per_hour: med_l,
        right_drain_pct_per_hour: med_r,
        imbalance_pct,
        faster_side,
        severity,
        sample_sessions: count,
    })
}

/// 选择用于长期纵向趋势评估的锚定工况（优先非待机中样本最多的工况）
fn pick_anchor_profile(valid_discharge: &[&BatterySession]) -> Option<UsageProfile> {
    let mut counts: BTreeMap<UsageProfile, u32> = BTreeMap::new();
    for s in valid_discharge {
        *counts.entry(s.profile).or_insert(0) += 1;
    }
    counts
        .iter()
        .filter(|(p, _)| **p != UsageProfile::ConnectedIdle)
        .max_by_key(|(_, c)| *c)
        .map(|(p, _)| *p)
        .or_else(|| counts.into_iter().max_by_key(|(_, c)| *c).map(|(p, _)| p))
}

fn compute_trend(
    all_sessions: &[BatterySession],
    baseline_reset_ms: Option<u64>,
) -> (BatteryTrendReport, Option<UsageProfile>) {
    let reset_floor = baseline_reset_ms.unwrap_or(0);
    let candidates: Vec<&BatterySession> = all_sessions
        .iter()
        .filter(|s| {
            s.kind == SessionKind::Discharge
                && s.is_valid
                && !s.excluded
                && s.start_ms >= reset_floor
                && s.drain_rate_pct_per_hour.is_some()
        })
        .collect();

    let Some(anchor_profile) = pick_anchor_profile(&candidates) else {
        return (
            BatteryTrendReport {
                status: TrendStatus::CollectingBaseline,
                anchor_profile: None,
                current_sessions: 0,
                required_sessions: BASELINE_MIN_SESSIONS,
                current_span_days: 0,
                required_span_days: BASELINE_MIN_SPAN_DAYS,
                baseline_started_ms: None,
                baseline_drain_pct_per_hour: None,
                baseline_estimated_hours: None,
                recent_drain_pct_per_hour: None,
                recent_estimated_hours: None,
                retention_pct: None,
                confidence: None,
                recent_session_count: 0,
            },
            None,
        );
    };

    let mut anchor_sessions: Vec<&BatterySession> = candidates
        .into_iter()
        .filter(|s| s.profile == anchor_profile)
        .collect();
    anchor_sessions.sort_by_key(|s| s.start_ms);

    let first_ts = anchor_sessions[0].start_ms;
    let last_ts = anchor_sessions[anchor_sessions.len() - 1].start_ms;
    let span_days = (last_ts.saturating_sub(first_ts) / MS_PER_DAY) as u32;
    let count = anchor_sessions.len() as u32;

    if count < BASELINE_MIN_SESSIONS || span_days < BASELINE_MIN_SPAN_DAYS {
        return (
            BatteryTrendReport {
                status: TrendStatus::CollectingBaseline,
                anchor_profile: Some(anchor_profile),
                current_sessions: count,
                required_sessions: BASELINE_MIN_SESSIONS,
                current_span_days: span_days,
                required_span_days: BASELINE_MIN_SPAN_DAYS,
                baseline_started_ms: Some(first_ts),
                baseline_drain_pct_per_hour: None,
                baseline_estimated_hours: None,
                recent_drain_pct_per_hour: None,
                recent_estimated_hours: None,
                retention_pct: None,
                confidence: None,
                recent_session_count: 0,
            },
            Some(anchor_profile),
        );
    }

    // 基线窗口：前 30 天（不足 3 条时兜底取最早 5 条）
    let base_window_end = first_ts.saturating_add((BASELINE_WINDOW_DAYS as u64) * MS_PER_DAY);
    let mut baseline_group: Vec<&BatterySession> = anchor_sessions
        .iter()
        .copied()
        .filter(|s| s.start_ms <= base_window_end)
        .collect();
    if baseline_group.len() < 3 {
        baseline_group = anchor_sessions
            .iter()
            .copied()
            .take(BASELINE_MIN_SESSIONS as usize)
            .collect();
    }
    let baseline_end_ms = baseline_group
        .last()
        .map(|s| s.start_ms)
        .unwrap_or(first_ts);
    let mut base_rates: Vec<f64> = baseline_group
        .iter()
        .filter_map(|s| s.drain_rate_pct_per_hour)
        .collect();
    let baseline_rate = median(&mut base_rates);

    // 近期窗口：最近 30 天且排除落在基线窗口内的重叠样本
    let recent_window_start = last_ts.saturating_sub((BASELINE_WINDOW_DAYS as u64) * MS_PER_DAY);
    let recent_group: Vec<&BatterySession> = anchor_sessions
        .iter()
        .copied()
        .filter(|s| s.start_ms >= recent_window_start && s.start_ms > baseline_end_ms)
        .collect();

    if span_days < COMPARE_MIN_TOTAL_SPAN_DAYS || recent_group.len() < COMPARE_MIN_RECENT_SESSIONS {
        return (
            BatteryTrendReport {
                status: TrendStatus::BaselineReady,
                anchor_profile: Some(anchor_profile),
                current_sessions: count,
                required_sessions: BASELINE_MIN_SESSIONS,
                current_span_days: span_days,
                required_span_days: BASELINE_MIN_SPAN_DAYS,
                baseline_started_ms: Some(first_ts),
                baseline_drain_pct_per_hour: baseline_rate,
                baseline_estimated_hours: baseline_rate.map(|r| 100.0 / r),
                recent_drain_pct_per_hour: None,
                recent_estimated_hours: None,
                retention_pct: None,
                confidence: None,
                recent_session_count: recent_group.len() as u32,
            },
            Some(anchor_profile),
        );
    }

    let mut recent_rates: Vec<f64> = recent_group
        .iter()
        .filter_map(|s| s.drain_rate_pct_per_hour)
        .collect();
    let recent_rate = median(&mut recent_rates);
    let retention_pct = match (baseline_rate, recent_rate) {
        (Some(br), Some(rr)) if rr > 0.0 => Some((br / rr * 100.0).clamp(10.0, 130.0)),
        _ => None,
    };
    let confidence = match recent_group.len() {
        0..=4 => TrendConfidence::Low,
        5..=9 => TrendConfidence::Medium,
        _ => TrendConfidence::High,
    };

    (
        BatteryTrendReport {
            status: TrendStatus::Comparing,
            anchor_profile: Some(anchor_profile),
            current_sessions: count,
            required_sessions: BASELINE_MIN_SESSIONS,
            current_span_days: span_days,
            required_span_days: BASELINE_MIN_SPAN_DAYS,
            baseline_started_ms: Some(first_ts),
            baseline_drain_pct_per_hour: baseline_rate,
            baseline_estimated_hours: baseline_rate.map(|r| 100.0 / r),
            recent_drain_pct_per_hour: recent_rate,
            recent_estimated_hours: recent_rate.map(|r| 100.0 / r),
            retention_pct,
            confidence: Some(confidence),
            recent_session_count: recent_group.len() as u32,
        },
        Some(anchor_profile),
    )
}

fn compute_weekly_trend(
    sessions: &[&BatterySession],
    target_profile: Option<UsageProfile>,
) -> Vec<WeeklyTrendPoint> {
    let mut by_week: BTreeMap<u64, Vec<f64>> = BTreeMap::new();
    for s in sessions {
        if let Some(p) = target_profile {
            if s.profile != p {
                continue;
            }
        }
        if let Some(rate) = s.drain_rate_pct_per_hour {
            let bucket = week_bucket_start_ms(s.start_ms);
            by_week.entry(bucket).or_default().push(rate);
        }
    }
    by_week
        .into_iter()
        .filter_map(|(week_start_ms, mut rates)| {
            let med = median(&mut rates)?;
            if med <= 0.0 {
                return None;
            }
            Some(WeeklyTrendPoint {
                week_start_ms,
                estimated_full_hours: 100.0 / med,
                median_drain_pct_per_hour: med,
                session_count: rates.len() as u32,
            })
        })
        .collect()
}

/// 组装完整的设备电池分析报告
pub fn build_report(
    meta: Option<&BatteryDeviceMeta>,
    all_samples: &[BatterySample],
    archived_sessions: &[BatterySession],
    range: BatteryTimeRange,
    now_ms: u64,
    storage_bytes: u64,
) -> BatteryReport {
    let form_factor = meta
        .map(|m| m.form_factor)
        .unwrap_or(FormFactor::TwsWithCase);
    let excluded = meta
        .map(|m| m.excluded_session_starts.as_slice())
        .unwrap_or(&[]);
    let baseline_reset_ms = meta.and_then(|m| m.baseline_reset_ms);

    let extracted = extract_sessions(all_samples, form_factor, excluded);
    let all_sessions = merge_sessions(archived_sessions, &extracted, excluded);

    let range_start_ms = range_start_ms_for(range, now_ms);
    let in_range_sessions: Vec<&BatterySession> = all_sessions
        .iter()
        .filter(|s| s.start_ms >= range_start_ms)
        .collect();

    let valid_discharge: Vec<&BatterySession> = in_range_sessions
        .iter()
        .copied()
        .filter(|s| s.kind == SessionKind::Discharge && s.is_valid && !s.excluded)
        .collect();

    let (profile_stats, primary_stat) = compute_profile_stats(&valid_discharge);
    let balance = if form_factor == FormFactor::TwsWithCase {
        compute_ear_balance(&valid_discharge)
    } else {
        None
    };

    let mut charge_rates: Vec<f64> = in_range_sessions
        .iter()
        .filter(|s| s.kind == SessionKind::Charge && s.is_valid && !s.excluded)
        .filter_map(|s| s.charge_rate_pct_per_10min)
        .collect();
    let median_charge_rate_pct_per_10min = median(&mut charge_rates);

    let (trend, anchor_profile) = compute_trend(&all_sessions, baseline_reset_ms);
    let trend_profile = anchor_profile.or_else(|| primary_stat.as_ref().map(|p| p.profile));
    let weekly_trend = compute_weekly_trend(&valid_discharge, trend_profile);

    let total_listening_mins: u64 = valid_discharge
        .iter()
        .filter(|s| s.profile != UsageProfile::ConnectedIdle)
        .map(|s| s.duration_ms / 60_000)
        .sum();
    let total_valid_sessions = valid_discharge.len() as u32;

    let timeline = build_timeline(all_samples, range_start_ms, DEFAULT_TIMELINE_MAX_POINTS);

    let mut sessions_desc: Vec<BatterySession> = in_range_sessions.into_iter().cloned().collect();
    sessions_desc.reverse();

    BatteryReport {
        meta: meta.cloned(),
        range,
        sample_count: all_samples.len() as u64,
        storage_bytes,
        total_valid_sessions,
        total_listening_mins,
        primary_stat,
        profile_stats,
        balance,
        median_charge_rate_pct_per_10min,
        trend,
        timeline,
        weekly_trend,
        sessions: sessions_desc,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::battery::{BatterySource, SampleEventKind};

    fn tws_sample(
        ts_ms: u64,
        left: Option<u8>,
        right: Option<u8>,
        charging: bool,
        audio: bool,
        anc: Option<AncMode>,
    ) -> BatterySample {
        BatterySample {
            ts_ms,
            event_kind: SampleEventKind::StateChange,
            source: BatterySource::ControlChannel,
            precision: BatteryPrecision::Exact1Pct,
            connected: true,
            left,
            right,
            case_box: Some(80),
            single: None,
            charging_left: charging,
            charging_right: charging,
            charging_case: false,
            charging_single: false,
            audio_active: audio,
            mic_active: false,
            anc_mode: anc,
            left_in_ear: Some(true),
            right_in_ear: Some(true),
        }
    }

    fn over_ear_sample(ts_ms: u64, single: u8, charging: bool, audio: bool) -> BatterySample {
        BatterySample {
            ts_ms,
            event_kind: SampleEventKind::StateChange,
            source: BatterySource::NativeIops,
            precision: BatteryPrecision::Exact1Pct,
            connected: true,
            left: None,
            right: None,
            case_box: None,
            single: Some(single),
            charging_left: false,
            charging_right: false,
            charging_case: false,
            charging_single: charging,
            audio_active: audio,
            mic_active: false,
            anc_mode: Some(AncMode::NoiseCancellation),
            left_in_ear: None,
            right_in_ear: None,
        }
    }

    fn make_meta(form_factor: FormFactor) -> BatteryDeviceMeta {
        BatteryDeviceMeta {
            mac: "00:bb:43:7c:ba:2b".into(),
            name: "Test Pods".into(),
            brand: "xiaomi".into(),
            model_id: Some("0x506C".into()),
            form_factor,
            first_seen_ms: 0,
            last_seen_ms: 0,
            baseline_reset_ms: None,
            excluded_session_starts: vec![],
        }
    }

    #[test]
    fn 工况归类与混合判定() {
        let mut s = tws_sample(
            0,
            Some(90),
            Some(90),
            false,
            true,
            Some(AncMode::NoiseCancellation),
        );
        assert_eq!(classify_sample_profile(&s), UsageProfile::AudioAnc);
        s.mic_active = true;
        assert_eq!(classify_sample_profile(&s), UsageProfile::CallMic);
        s.mic_active = false;
        s.audio_active = false;
        assert_eq!(classify_sample_profile(&s), UsageProfile::ConnectedIdle);

        // 10 分钟 ANC + 10 分钟通透 => Mixed
        let samples = vec![
            tws_sample(
                0,
                Some(90),
                Some(90),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            tws_sample(
                10 * 60_000,
                Some(85),
                Some(85),
                false,
                true,
                Some(AncMode::Transparency),
            ),
            tws_sample(
                20 * 60_000,
                Some(80),
                Some(80),
                false,
                true,
                Some(AncMode::Transparency),
            ),
        ];
        let sessions = extract_sessions(&samples, FormFactor::TwsWithCase, &[]);
        assert_eq!(sessions.len(), 1);
        assert_eq!(sessions[0].profile, UsageProfile::Mixed);
        assert!(sessions[0].is_valid);
    }

    #[test]
    fn 粗粒度十百分比广播被忽略不污染精确会话() {
        let mut coarse = tws_sample(
            12 * 60_000,
            Some(80),
            Some(80),
            false,
            true,
            Some(AncMode::Off),
        );
        coarse.precision = BatteryPrecision::Coarse10Pct;
        let samples = vec![
            tws_sample(0, Some(90), Some(90), false, true, Some(AncMode::Off)),
            tws_sample(
                10 * 60_000,
                Some(85),
                Some(85),
                false,
                true,
                Some(AncMode::Off),
            ),
            coarse,
            tws_sample(
                20 * 60_000,
                Some(80),
                Some(80),
                false,
                true,
                Some(AncMode::Off),
            ),
        ];
        let sessions = extract_sessions(&samples, FormFactor::TwsWithCase, &[]);
        assert_eq!(sessions.len(), 1);
        assert_eq!(sessions[0].start_left, Some(90));
        assert_eq!(sessions[0].end_left, Some(80));
        assert_eq!(sessions[0].sample_count, 3);
        assert!(sessions[0].is_valid);
    }

    #[test]
    fn 休眠_超间隔_回弹大于二切段_微回弹一不切() {
        let t = 60_000u64;
        let mut sleep = tws_sample(25 * t, None, None, false, false, None);
        sleep.event_kind = SampleEventKind::SystemSleep;
        sleep.precision = BatteryPrecision::None;

        let samples = vec![
            // 段 1：含 +1% 微回弹，不切段（间隔均 ≤ 12 分钟）
            tws_sample(0, Some(90), Some(90), false, true, Some(AncMode::Off)),
            tws_sample(10 * t, Some(85), Some(85), false, true, Some(AncMode::Off)),
            tws_sample(11 * t, Some(86), Some(85), false, true, Some(AncMode::Off)),
            tws_sample(20 * t, Some(80), Some(80), false, true, Some(AncMode::Off)),
            // 休眠切段
            sleep,
            // 段 2：+4% 异常回弹触发切段
            tws_sample(30 * t, Some(78), Some(78), false, true, Some(AncMode::Off)),
            tws_sample(40 * t, Some(70), Some(70), false, true, Some(AncMode::Off)),
            tws_sample(41 * t, Some(74), Some(70), false, true, Some(AncMode::Off)),
            // 间隔 13 分钟超过 12 分钟切段
            tws_sample(54 * t, Some(68), Some(68), false, true, Some(AncMode::Off)),
            tws_sample(64 * t, Some(64), Some(64), false, true, Some(AncMode::Off)),
            tws_sample(74 * t, Some(60), Some(60), false, true, Some(AncMode::Off)),
        ];
        let sessions = extract_sessions(&samples, FormFactor::TwsWithCase, &[]);
        let valid: Vec<_> = sessions.iter().filter(|s| s.is_valid).collect();
        assert_eq!(valid.len(), 2);
        assert_eq!(valid[0].start_ms, 0);
        assert_eq!(valid[0].end_ms, 20 * t);
        assert_eq!(valid[1].start_ms, 54 * t);
        assert_eq!(valid[1].end_ms, 74 * t);
    }

    #[test]
    fn 有效门槛边界_19分钟或掉电4无效_20分钟掉电5有效() {
        let t = 60_000u64;
        let s_short = vec![
            tws_sample(0, Some(90), Some(90), false, true, Some(AncMode::Off)),
            tws_sample(10 * t, Some(85), Some(85), false, true, Some(AncMode::Off)),
            tws_sample(19 * t, Some(80), Some(80), false, true, Some(AncMode::Off)),
        ];
        assert!(!extract_sessions(&s_short, FormFactor::TwsWithCase, &[])[0].is_valid);

        let s_low_drop = vec![
            tws_sample(0, Some(90), Some(90), false, true, Some(AncMode::Off)),
            tws_sample(10 * t, Some(88), Some(88), false, true, Some(AncMode::Off)),
            tws_sample(20 * t, Some(86), Some(86), false, true, Some(AncMode::Off)),
        ];
        assert!(!extract_sessions(&s_low_drop, FormFactor::TwsWithCase, &[])[0].is_valid);

        let s_exact = vec![
            tws_sample(0, Some(90), Some(90), false, true, Some(AncMode::Off)),
            tws_sample(10 * t, Some(87), Some(87), false, true, Some(AncMode::Off)),
            tws_sample(20 * t, Some(85), Some(85), false, true, Some(AncMode::Off)),
        ];
        assert!(extract_sessions(&s_exact, FormFactor::TwsWithCase, &[])[0].is_valid);
    }

    #[test]
    fn 双耳均衡度分级() {
        let meta = make_meta(FormFactor::TwsWithCase);
        let mk_pair = |l_drop: u8, r_drop: u8| {
            let mut pts = Vec::new();
            // 每 10 分钟一个样本点，模拟持续连接 1 小时
            for i in 0..=6u8 {
                let ts = (i as u64) * 10 * 60_000;
                let lv = 100 - ((l_drop as u16 * i as u16) / 6) as u8;
                let rv = 100 - ((r_drop as u16 * i as u16) / 6) as u8;
                pts.push(tws_sample(
                    ts,
                    Some(lv),
                    Some(rv),
                    false,
                    true,
                    Some(AncMode::NoiseCancellation),
                ));
            }
            pts
        };
        let r_bal = build_report(
            Some(&meta),
            &mk_pair(20, 19),
            &[],
            BatteryTimeRange::Days30,
            4_000_000,
            0,
        );
        assert_eq!(
            r_bal.balance.unwrap().severity,
            EarBalanceSeverity::Balanced
        );

        let r_mild = build_report(
            Some(&meta),
            &mk_pair(20, 17),
            &[],
            BatteryTimeRange::Days30,
            4_000_000,
            0,
        );
        let b_mild = r_mild.balance.unwrap();
        assert_eq!(b_mild.severity, EarBalanceSeverity::Mild);
        assert_eq!(b_mild.faster_side, FasterDrainSide::Left);

        let r_notice = build_report(
            Some(&meta),
            &mk_pair(15, 25),
            &[],
            BatteryTimeRange::Days30,
            4_000_000,
            0,
        );
        let b_notice = r_notice.balance.unwrap();
        assert_eq!(b_notice.severity, EarBalanceSeverity::Noticeable);
        assert_eq!(b_notice.faster_side, FasterDrainSide::Right);
    }

    #[test]
    fn 头戴式放电与充电速度统计() {
        let meta = make_meta(FormFactor::OverEarSingle);
        let t = 60_000u64;
        let samples = vec![
            over_ear_sample(0, 80, false, true),
            over_ear_sample(10 * t, 78, false, true),
            over_ear_sample(20 * t, 76, false, true),
            over_ear_sample(30 * t, 75, false, true),
            over_ear_sample(40 * t, 73, false, true),
            over_ear_sample(50 * t, 71, false, true),
            over_ear_sample(60 * t, 70, false, true),
            over_ear_sample(70 * t, 70, true, false),
            over_ear_sample(80 * t, 85, true, false),
        ];
        let report = build_report(
            Some(&meta),
            &samples,
            &[],
            BatteryTimeRange::Days30,
            90 * t,
            0,
        );
        assert!(report.balance.is_none());
        let p = report.primary_stat.unwrap();
        assert!((p.median_drain_pct_per_hour - 10.0).abs() < 0.01);
        assert!((p.estimated_full_hours - 10.0).abs() < 0.01);
        assert!((report.median_charge_rate_pct_per_10min.unwrap() - 15.0).abs() < 0.01);
    }

    #[test]
    fn 个人基线冷启动_对比留存_排除与重置() {
        let mut meta = make_meta(FormFactor::OverEarSingle);
        let mut sessions = Vec::new();
        // 先放 4 条，不足 5 条应为 CollectingBaseline
        for i in 0..4u64 {
            sessions.push(BatterySession {
                start_ms: i * 2 * MS_PER_DAY,
                end_ms: i * 2 * MS_PER_DAY + 3_600_000,
                duration_ms: 3_600_000,
                kind: SessionKind::Discharge,
                profile: UsageProfile::AudioAnc,
                start_left: None,
                start_right: None,
                start_case_box: None,
                start_single: Some(90),
                end_left: None,
                end_right: None,
                end_case_box: None,
                end_single: Some(80),
                drop_left: None,
                drop_right: None,
                drop_single: Some(10),
                gain_left: None,
                gain_right: None,
                gain_single: None,
                drain_rate_pct_per_hour: Some(10.0),
                left_drain_rate: None,
                right_drain_rate: None,
                charge_rate_pct_per_10min: None,
                is_valid: true,
                excluded: false,
                sample_count: 10,
            });
        }
        let r1 = build_report(
            Some(&meta),
            &[],
            &sessions,
            BatteryTimeRange::All,
            10 * MS_PER_DAY,
            0,
        );
        assert_eq!(r1.trend.status, TrendStatus::CollectingBaseline);
        assert_eq!(r1.trend.current_sessions, 4);

        // 补足第 5 条（第 8 天），跨度 ≥ 7 天但 < 21 天 => BaselineReady
        sessions.push(BatterySession {
            start_ms: 8 * MS_PER_DAY,
            ..sessions[0].clone()
        });
        let r2 = build_report(
            Some(&meta),
            &[],
            &sessions,
            BatteryTimeRange::All,
            10 * MS_PER_DAY,
            0,
        );
        assert_eq!(r2.trend.status, TrendStatus::BaselineReady);

        // 在第 35、38、42 天加 3 条掉电速度变快（12.5%/h，留存 80%）=> Comparing (Low)
        for day in [35u64, 38, 42] {
            sessions.push(BatterySession {
                start_ms: day * MS_PER_DAY,
                end_ms: day * MS_PER_DAY + 3_600_000,
                drain_rate_pct_per_hour: Some(12.5),
                ..sessions[0].clone()
            });
        }
        let r3 = build_report(
            Some(&meta),
            &[],
            &sessions,
            BatteryTimeRange::All,
            45 * MS_PER_DAY,
            0,
        );
        assert_eq!(r3.trend.status, TrendStatus::Comparing);
        assert!((r3.trend.retention_pct.unwrap() - 80.0).abs() < 0.01);
        assert_eq!(r3.trend.confidence, Some(TrendConfidence::Low));

        // 排除一条近期样本后不足 3 条 => 退回 BaselineReady
        meta.excluded_session_starts = vec![42 * MS_PER_DAY];
        let r4 = build_report(
            Some(&meta),
            &[],
            &sessions,
            BatteryTimeRange::All,
            45 * MS_PER_DAY,
            0,
        );
        assert_eq!(r4.trend.status, TrendStatus::BaselineReady);

        // 重置基线到第 35 天，仅剩 2 条未排除 => CollectingBaseline
        meta.baseline_reset_ms = Some(35 * MS_PER_DAY);
        let r5 = build_report(
            Some(&meta),
            &[],
            &sessions,
            BatteryTimeRange::All,
            45 * MS_PER_DAY,
            0,
        );
        assert_eq!(r5.trend.status, TrendStatus::CollectingBaseline);
        assert_eq!(r5.trend.current_sessions, 2);
    }

    #[test]
    fn 时间线在休眠和断连处递增_segment_id() {
        let mut sleep = tws_sample(60_000, None, None, false, false, None);
        sleep.event_kind = SampleEventKind::SystemSleep;
        sleep.precision = BatteryPrecision::None;
        let mut disc = tws_sample(180_000, Some(80), Some(80), false, false, None);
        disc.connected = false;

        let samples = vec![
            tws_sample(0, Some(90), Some(90), false, true, None),
            sleep,
            tws_sample(120_000, Some(85), Some(85), false, true, None),
            disc,
            tws_sample(240_000, Some(80), Some(80), false, true, None),
        ];
        let tl = build_timeline(&samples, 0, 100);
        assert_eq!(tl.len(), 3);
        assert_eq!(tl[0].segment_id, 0);
        assert_eq!(tl[1].segment_id, 1);
        assert_eq!(tl[2].segment_id, 2);
    }

    #[test]
    fn 极短碎片被过滤且异常极端速率不外泄() {
        let t = 60_000u64;
        // 1 分钟碎片应直接过滤
        let tiny = vec![
            tws_sample(0, Some(90), Some(90), false, true, Some(AncMode::Off)),
            tws_sample(t, Some(80), Some(80), false, true, Some(AncMode::Off)),
        ];
        assert!(extract_sessions(&tiny, FormFactor::TwsWithCase, &[]).is_empty());

        // 6 分钟暴跌 20%（折合 200%/h，超上限 80%/h），速率应置为 None 且标记无效
        let spike = vec![
            tws_sample(0, Some(90), Some(90), false, true, Some(AncMode::Off)),
            tws_sample(6 * t, Some(70), Some(70), false, true, Some(AncMode::Off)),
        ];
        let sessions = extract_sessions(&spike, FormFactor::TwsWithCase, &[]);
        assert_eq!(sessions.len(), 1);
        assert!(!sessions[0].is_valid);
        assert!(sessions[0].drain_rate_pct_per_hour.is_none());
        assert!(sessions[0].left_drain_rate.is_none());
        assert!(sessions[0].right_drain_rate.is_none());
    }

    #[test]
    fn 单耳中途入盒仍保留子区间真实起止电量() {
        let t = 60_000u64;
        let samples = vec![
            tws_sample(
                0,
                Some(82),
                Some(86),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            tws_sample(
                10 * t,
                Some(78),
                Some(82),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            tws_sample(
                20 * t,
                Some(74),
                Some(78),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            // 左耳中途停止上报（None），右耳继续放电
            tws_sample(
                30 * t,
                None,
                Some(74),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
        ];
        let sessions = extract_sessions(&samples, FormFactor::TwsWithCase, &[]);
        assert_eq!(sessions.len(), 1);
        assert_eq!(sessions[0].start_left, Some(82));
        assert_eq!(sessions[0].end_left, Some(74));
        assert_eq!(sessions[0].start_right, Some(86));
        assert_eq!(sessions[0].end_right, Some(74));
        assert!(sessions[0].left_drain_rate.is_some());
        assert!(sessions[0].right_drain_rate.is_some());
    }

    #[test]
    fn 时间线在充放电切换_精度切换与异常突跳处递增_segment_id() {
        let t = 60_000u64;
        let mut coarse = tws_sample(2 * t, Some(88), Some(88), false, true, None);
        coarse.precision = BatteryPrecision::Coarse10Pct;

        let samples = vec![
            // 段 0
            tws_sample(0, Some(90), Some(90), false, true, None),
            // 充放电切换 -> 段 1
            tws_sample(t, Some(90), Some(90), true, false, None),
            // 充电切回 + 精度切换 -> 段 2
            coarse,
            // 精度切回 -> 段 3
            tws_sample(3 * t, Some(88), Some(88), false, true, None),
            // 非充电单步回升 +6% (>5%) -> 段 4
            tws_sample(4 * t, Some(94), Some(88), false, true, None),
            // 非充电单步断崖下跌 -16% (>15%) -> 段 5
            tws_sample(5 * t, Some(78), Some(88), false, true, None),
        ];
        let tl = build_timeline(&samples, 0, 100);
        let segs: Vec<u32> = tl.iter().map(|p| p.segment_id).collect();
        assert_eq!(segs, vec![0, 1, 2, 3, 4, 5]);
    }
}
