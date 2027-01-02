//! 电池会话切分、工况归类、双耳均衡度与个人基线趋势分析（纯函数，无 I/O）。

use super::{
    week_bucket_start_ms, BatteryDeviceMeta, BatteryFragment, BatteryPrecision, BatteryReport,
    BatterySample, BatterySession, BatteryTimeRange, BatteryTimelinePoint, BatteryTrendReport,
    EarBalanceReport, EarBalanceSeverity, FasterDrainSide, LiveBatteryEstimate, LiveBatteryInput,
    ProfileBatteryStat, ProfileDuration, SessionDiagnosisTag, SessionKind, SessionTimelineSlice,
    TimelineGapSpan, TimelineSlopeNote, TrendConfidence, TrendStatus, UsageProfile,
    WeeklyTrendPoint, BALANCE_MIN_SESSIONS, BASELINE_MIN_SESSIONS, BASELINE_MIN_SPAN_DAYS,
    BASELINE_WINDOW_DAYS, EAR_BALANCE_MIN_DUAL_WEAR_RATIO, MS_PER_DAY,
    MULTIPOINT_IDLE_MIN_DURATION_MS, MULTIPOINT_IDLE_MIN_RATE, PAUSE_DEBOUNCE_MAX_MS,
    SESSION_MAX_GAP_MS, TIMELINE_SHORT_GAP_MS, VALID_DISCHARGE_MIN_DROP_PCT,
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
/// 主导工况时间占比门槛（70%）
const DOMINANT_PROFILE_SHARE: f64 = 0.70;
/// 高纯净度会话门槛（85%）
const HIGH_PURITY_SHARE: f64 = 0.85;
/// 通话斜率陡增对比倍数（相对其他活跃工况）
const CALL_SLOPE_SPIKE_RATIO: f64 = 1.15;
/// 无其他活跃子段时判定通话斜率偏陡的绝对阈值（%/h）
const CALL_SLOPE_SPIKE_ABS_RATE: f64 = 22.0;
/// 单耳提前离线判定时间差（5 分钟）
const SINGLE_EAR_EARLY_OFFLINE_MS: u64 = 5 * 60 * 1000;
/// 充电盒补电消耗比有效范围（每满充双耳一次消耗盒电量 %）
const MIN_CASE_CHARGE_DROP_PCT: u8 = 5;
const MIN_AVG_EAR_GAIN_FOR_CASE_COST: f64 = 15.0;
const MIN_CASE_COST_PCT_PER_FULL: f64 = 15.0;
const MAX_CASE_COST_PCT_PER_FULL: f64 = 150.0;
/// 时间轴纯净段斜率标注最少时长
const SLOPE_NOTE_MIN_SPAN_MS: u64 = 10 * 60 * 1000;
const SLOPE_NOTE_SINGLE_RUN_MIN_SPAN_MS: u64 = 5 * 60 * 1000;
const MAX_SLOPE_NOTES: usize = 3;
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

/// 计算去抖后的会话工况分布、主导工况与主导占比。
/// 相邻活跃工况之间 `≤ 3 分钟` 的短暂停音（`ConnectedIdle`）会归并入相邻活跃段。
fn analyze_profile_segments(
    points: &[&BatterySample],
) -> (UsageProfile, f64, Vec<ProfileDuration>) {
    if points.is_empty() {
        return (UsageProfile::ConnectedIdle, 0.0, Vec::new());
    }
    if points.len() == 1 {
        let p = classify_sample_profile(points[0]);
        return (
            p,
            1.0,
            vec![ProfileDuration {
                profile: p,
                minutes: 0,
            }],
        );
    }

    // 1. 先按相邻样本归并连续同工况段
    let mut runs: Vec<(UsageProfile, u64)> = Vec::new();
    for pair in points.windows(2) {
        let dt = pair[1].ts_ms.saturating_sub(pair[0].ts_ms);
        if dt == 0 {
            continue;
        }
        let prof = classify_sample_profile(pair[0]);
        if let Some(last) = runs.last_mut() {
            if last.0 == prof {
                last.1 += dt;
                continue;
            }
        }
        runs.push((prof, dt));
    }
    if runs.is_empty() {
        let p = classify_sample_profile(points[0]);
        return (
            p,
            1.0,
            vec![ProfileDuration {
                profile: p,
                minutes: 0,
            }],
        );
    }

    // 2. 短暂停音（≤ 3 分钟）去抖：夹在两段活跃工况间的 ConnectedIdle 归并入相邻活跃段
    let mut debounced: Vec<(UsageProfile, u64)> = runs.clone();
    if debounced.len() >= 3 {
        let mut idx = 1;
        while idx + 1 < debounced.len() {
            if debounced[idx].0 == UsageProfile::ConnectedIdle
                && debounced[idx].1 <= PAUSE_DEBOUNCE_MAX_MS
                && debounced[idx - 1].0 != UsageProfile::ConnectedIdle
                && debounced[idx + 1].0 != UsageProfile::ConnectedIdle
            {
                let pause_dur = debounced[idx].1;
                if debounced[idx - 1].0 == debounced[idx + 1].0 {
                    debounced[idx - 1].1 += pause_dur + debounced[idx + 1].1;
                    debounced.remove(idx + 1);
                    debounced.remove(idx);
                    continue;
                }
                if debounced[idx - 1].1 >= debounced[idx + 1].1 {
                    debounced[idx - 1].1 += pause_dur;
                } else {
                    debounced[idx + 1].1 += pause_dur;
                }
                debounced.remove(idx);
                continue;
            }
            idx += 1;
        }
    }

    // 3. 汇总去抖后各工况总时长
    let mut durations: BTreeMap<UsageProfile, u64> = BTreeMap::new();
    let mut total_ms: u64 = 0;
    for (prof, dt) in debounced {
        *durations.entry(prof).or_insert(0) += dt;
        total_ms += dt;
    }
    if total_ms == 0 {
        let p = classify_sample_profile(points[0]);
        return (
            p,
            1.0,
            vec![ProfileDuration {
                profile: p,
                minutes: 0,
            }],
        );
    }

    let mut breakdown: Vec<ProfileDuration> = durations
        .iter()
        .map(|(&prof, &dt)| {
            let mins = ((dt as f64) / 60_000.0).round() as u64;
            ProfileDuration {
                profile: prof,
                minutes: if dt > 0 && mins == 0 { 1 } else { mins },
            }
        })
        .collect();
    breakdown.sort_by(|a, b| {
        b.minutes
            .cmp(&a.minutes)
            .then_with(|| a.profile.cmp(&b.profile))
    });

    if let Some((top_prof, top_dur)) = durations.into_iter().max_by_key(|(_, d)| *d) {
        let ratio = (top_dur as f64) / (total_ms as f64);
        let chosen = if ratio >= DOMINANT_PROFILE_SHARE {
            top_prof
        } else {
            UsageProfile::Mixed
        };
        return (chosen, ratio, breakdown);
    }
    (UsageProfile::Mixed, 0.0, breakdown)
}

/// 线性插值计算已排序切片的分位数（p 位于 0.0..=1.0）
fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    if sorted.len() == 1 {
        return sorted[0];
    }
    let pos = p.clamp(0.0, 1.0) * ((sorted.len() - 1) as f64);
    let lo = pos.floor() as usize;
    let hi = pos.ceil() as usize;
    if lo == hi {
        sorted[lo]
    } else {
        let frac = pos - (lo as f64);
        sorted[lo] + (sorted[hi] - sorted[lo]) * frac
    }
}

/// 从样品点对计算 TWS 双耳同时在耳占比；若设备无任何佩戴检测读数则返回 None
fn compute_dual_ear_wear_ratio(points: &[&BatterySample], form_factor: FormFactor) -> Option<f64> {
    if form_factor != FormFactor::TwsWithCase || points.len() < 2 {
        return None;
    }
    let mut known_ms: u64 = 0;
    let mut dual_ms: u64 = 0;
    for pair in points.windows(2) {
        let dt = pair[1].ts_ms.saturating_sub(pair[0].ts_ms);
        if dt == 0 {
            continue;
        }
        let s = pair[0];
        if s.left_in_ear.is_some() || s.right_in_ear.is_some() {
            known_ms += dt;
            if s.left_in_ear == Some(true) && s.right_in_ear == Some(true) {
                dual_ms += dt;
            }
        }
    }
    (known_ms > 0).then(|| (dual_ms as f64) / (known_ms as f64))
}

/// 计算单条连续样本子区间的平均非充电掉电速率（%/h）
fn compute_subrun_drain_rate(points: &[&BatterySample], form_factor: FormFactor) -> Option<f64> {
    if points.len() < 2 {
        return None;
    }
    let dur = points[points.len() - 1]
        .ts_ms
        .saturating_sub(points[0].ts_ms);
    if dur < MIN_RATE_SPAN_MS {
        return None;
    }
    match form_factor {
        FormFactor::OverEarSingle => {
            compute_ear_discharge_rate(points, |p| p.single, |p| p.charging_single)
                .and_then(|s| s.rate)
        }
        FormFactor::TwsWithCase => {
            let rl = compute_ear_discharge_rate(points, |p| p.left, |p| p.charging_left)
                .and_then(|s| s.rate);
            let rr = compute_ear_discharge_rate(points, |p| p.right, |p| p.charging_right)
                .and_then(|s| s.rate);
            match (rl, rr) {
                (Some(a), Some(b)) => Some((a + b) / 2.0),
                (Some(a), None) => Some(a),
                (None, Some(b)) => Some(b),
                (None, None) => None,
            }
            .filter(|&r| r > MIN_VALID_DRAIN_RATE && r <= MAX_VALID_DRAIN_RATE)
        }
    }
}

/// 检测会话内是否存在通话切入引起的斜率陡增
fn detect_call_slope_spike(points: &[&BatterySample], form_factor: FormFactor) -> bool {
    if points.len() < 2 {
        return false;
    }
    let mut call_rates: Vec<f64> = Vec::new();
    let mut other_active_rates: Vec<f64> = Vec::new();

    let mut run_start = 0usize;
    let mut run_prof = classify_sample_profile(points[0]);
    for i in 1..points.len() {
        let p = classify_sample_profile(points[i]);
        if p != run_prof {
            // 将边界点纳入前一段以覆盖完整时长
            let slice = &points[run_start..=i];
            if let Some(r) = compute_subrun_drain_rate(slice, form_factor) {
                if run_prof == UsageProfile::CallMic {
                    call_rates.push(r);
                } else if run_prof != UsageProfile::ConnectedIdle {
                    other_active_rates.push(r);
                }
            }
            run_start = i;
            run_prof = p;
        }
    }
    let tail = &points[run_start..];
    if let Some(r) = compute_subrun_drain_rate(tail, form_factor) {
        if run_prof == UsageProfile::CallMic {
            call_rates.push(r);
        } else if run_prof != UsageProfile::ConnectedIdle {
            other_active_rates.push(r);
        }
    }

    let Some(call_rate) = median(&mut call_rates) else {
        return false;
    };
    if let Some(other_rate) = median(&mut other_active_rates) {
        call_rate >= other_rate * CALL_SLOPE_SPIKE_RATIO
    } else {
        call_rate >= CALL_SLOPE_SPIKE_ABS_RATE
    }
}

/// 检测 TWS 会话内是否存在单耳提前离线或入盒
fn detect_single_ear_early_offline(
    points: &[&BatterySample],
    form_factor: FormFactor,
    end_ms: u64,
) -> bool {
    if form_factor != FormFactor::TwsWithCase || points.len() < 2 {
        return false;
    }
    let last_left = points
        .iter()
        .rev()
        .find(|p| p.left.is_some() && !p.charging_left)
        .map(|p| p.ts_ms);
    let last_right = points
        .iter()
        .rev()
        .find(|p| p.right.is_some() && !p.charging_right)
        .map(|p| p.ts_ms);

    match (last_left, last_right) {
        (Some(lt), Some(rt)) => {
            lt.abs_diff(rt) >= SINGLE_EAR_EARLY_OFFLINE_MS
                || end_ms.saturating_sub(lt) >= SINGLE_EAR_EARLY_OFFLINE_MS
                || end_ms.saturating_sub(rt) >= SINGLE_EAR_EARLY_OFFLINE_MS
        }
        (Some(_), None) | (None, Some(_)) => true,
        (None, None) => false,
    }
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

    let (profile, dominant_ratio, profile_breakdown) = analyze_profile_segments(points);
    let dual_ear_wear_ratio = compute_dual_ear_wear_ratio(points, form_factor);

    let mut diagnosis_tags = Vec::new();
    if profile == UsageProfile::ConnectedIdle
        && duration_ms >= MULTIPOINT_IDLE_MIN_DURATION_MS
        && drain_rate.is_some_and(|r| r >= MULTIPOINT_IDLE_MIN_RATE)
    {
        diagnosis_tags.push(SessionDiagnosisTag::SuspectedMultipointIdle);
    }
    if detect_call_slope_spike(points, form_factor) {
        diagnosis_tags.push(SessionDiagnosisTag::CallSlopeSpike);
    }
    if detect_single_ear_early_offline(points, form_factor, last.ts_ms) {
        diagnosis_tags.push(SessionDiagnosisTag::SingleEarEarlyOffline);
    }
    if is_valid
        && dominant_ratio >= HIGH_PURITY_SHARE
        && profile != UsageProfile::Mixed
        && !diagnosis_tags.contains(&SessionDiagnosisTag::SuspectedMultipointIdle)
    {
        diagnosis_tags.push(SessionDiagnosisTag::HighPurity);
    }

    Some(BatterySession {
        start_ms: first.ts_ms,
        end_ms: last.ts_ms,
        duration_ms,
        kind: SessionKind::Discharge,
        profile,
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
        profile_breakdown,
        diagnosis_tags,
        dual_ear_wear_ratio,
        dominant_profile_ratio: dominant_ratio,
        case_charge_cost_pct_per_full: None,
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

    let (profile, dominant_ratio, profile_breakdown) = analyze_profile_segments(points);
    let case_charge_cost_pct_per_full = if form_factor == FormFactor::TwsWithCase
        && is_valid
        && points.iter().all(|p| !p.charging_case)
    {
        match (first.case_box, last.case_box) {
            (Some(sc), Some(ec)) => {
                let case_drop = sc.saturating_sub(ec);
                let avg_gain = match (gain_left, gain_right) {
                    (Some(gl), Some(gr)) => (gl as f64 + gr as f64) / 2.0,
                    (Some(gl), None) => gl as f64,
                    (None, Some(gr)) => gr as f64,
                    (None, None) => 0.0,
                };
                if case_drop >= MIN_CASE_CHARGE_DROP_PCT
                    && avg_gain >= MIN_AVG_EAR_GAIN_FOR_CASE_COST
                {
                    let cost = (case_drop as f64) / (avg_gain / 100.0);
                    (MIN_CASE_COST_PCT_PER_FULL..=MAX_CASE_COST_PCT_PER_FULL)
                        .contains(&cost)
                        .then_some(cost)
                } else {
                    None
                }
            }
            _ => None,
        }
    } else {
        None
    };

    Some(BatterySession {
        start_ms: first.ts_ms,
        end_ms: last.ts_ms,
        duration_ms,
        kind: SessionKind::Charge,
        profile,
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
        profile_breakdown,
        diagnosis_tags: Vec::new(),
        dual_ear_wear_ratio: None,
        dominant_profile_ratio: dominant_ratio,
        case_charge_cost_pct_per_full,
    })
}

/// 将样本切片转为按 `ts_ms` 升序排列的引用列表；若输入已有序则跳过排序（O(n) 检查）
fn prepare_sorted_refs(samples: &[BatterySample]) -> Vec<&BatterySample> {
    let mut refs: Vec<&BatterySample> = samples.iter().collect();
    if !refs.windows(2).all(|w| w[0].ts_ms <= w[1].ts_ms) {
        refs.sort_by_key(|s| s.ts_ms);
    }
    refs
}

/// 单趟扫描已排序样本，同时提取放电/充电会话与（可选）极短放电碎片
fn extract_sessions_and_fragments_sorted(
    sorted: &[&BatterySample],
    form_factor: FormFactor,
    excluded_starts: &[u64],
    collect_fragments: bool,
) -> (Vec<BatterySession>, Vec<BatteryFragment>) {
    if sorted.is_empty() {
        return (Vec::new(), Vec::new());
    }
    let excluded_set: BTreeSet<u64> = excluded_starts.iter().copied().collect();

    let mut sessions = Vec::new();
    let mut fragments = Vec::new();
    let mut dis_buf: Vec<&BatterySample> = Vec::new();
    let mut chg_buf: Vec<&BatterySample> = Vec::new();

    let flush_dis = |buf: &mut Vec<&BatterySample>,
                     out_sessions: &mut Vec<BatterySession>,
                     out_fragments: &mut Vec<BatteryFragment>| {
        if buf.len() >= 2 {
            let first = buf[0];
            let last = buf[buf.len() - 1];
            let duration_ms = last.ts_ms.saturating_sub(first.ts_ms);
            if duration_ms < MIN_VISIBLE_DISCHARGE_MS {
                if collect_fragments {
                    out_fragments.push(BatteryFragment {
                        start_ms: first.ts_ms,
                        end_ms: last.ts_ms,
                        duration_ms,
                        sample_count: buf.len() as u32,
                    });
                }
            } else if let Some(s) = finalize_discharge(buf, form_factor, &excluded_set) {
                out_sessions.push(s);
            }
        }
        buf.clear();
    };
    let flush_chg = |buf: &mut Vec<&BatterySample>, out: &mut Vec<BatterySession>| {
        if let Some(s) = finalize_charge(buf, form_factor, &excluded_set) {
            out.push(s);
        }
        buf.clear();
    };

    for &sample in sorted {
        // 系统休眠/唤醒强行切段
        if sample.is_system_event() {
            flush_dis(&mut dis_buf, &mut sessions, &mut fragments);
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
                flush_dis(&mut dis_buf, &mut sessions, &mut fragments);
            }
            dis_buf.push(sample);
        } else {
            flush_dis(&mut dis_buf, &mut sessions, &mut fragments);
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

    flush_dis(&mut dis_buf, &mut sessions, &mut fragments);
    flush_chg(&mut chg_buf, &mut sessions);
    sessions.sort_by_key(|s| (s.start_ms, s.kind));
    if collect_fragments {
        fragments.sort_by_key(|f| f.start_ms);
    }
    (sessions, fragments)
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
    let sorted = prepare_sorted_refs(samples);
    extract_sessions_and_fragments_sorted(&sorted, form_factor, excluded_starts, false).0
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
            mic_active: s.mic_active,
            left_in_ear: s.left_in_ear,
            right_in_ear: s.right_in_ear,
            precision: s.precision,
        });
    }

    downsample_preserving_segments(points, max_points.max(2))
}

/// 收集被主会话列表过滤掉的极短放电碎片（`< 2 分钟`），供左栏底部折叠条展示
pub fn extract_short_fragments(
    samples: &[BatterySample],
    form_factor: FormFactor,
) -> Vec<BatteryFragment> {
    if samples.is_empty() {
        return Vec::new();
    }
    let sorted = prepare_sorted_refs(samples);
    extract_sessions_and_fragments_sorted(&sorted, form_factor, &[], true).1
}

/// 倒序单次扫描已排序样本，定位 `[range_start_ms, now_ms]` 范围内最后一条已连接且含有效电量的读数
fn find_last_known_point(
    sorted: &[&BatterySample],
    range_start_ms: u64,
    now_ms: u64,
) -> Option<BatteryTimelinePoint> {
    for &s in sorted.iter().rev() {
        if s.ts_ms > now_ms {
            continue;
        }
        if s.ts_ms < range_start_ms {
            break;
        }
        if !s.is_system_event() && s.connected && s.has_battery() {
            return Some(BatteryTimelinePoint {
                ts_ms: s.ts_ms,
                segment_id: 0,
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
                mic_active: s.mic_active,
                left_in_ear: s.left_in_ear,
                right_in_ear: s.right_in_ear,
                precision: s.precision,
            });
        }
    }
    None
}

/// 按单个会话时间区间切片，输出紧密四轨时间点、短断档虚线桥与纯净子区间斜率标注
pub fn build_session_timeline(
    samples: &[BatterySample],
    session_start_ms: u64,
    session_end_ms: u64,
    form_factor: FormFactor,
) -> SessionTimelineSlice {
    let mut sorted: Vec<&BatterySample> = samples
        .iter()
        .filter(|s| {
            s.ts_ms >= session_start_ms
                && s.ts_ms <= session_end_ms
                && !s.is_system_event()
                && s.has_battery()
        })
        .collect();
    sorted.sort_by_key(|s| s.ts_ms);

    if sorted.is_empty() {
        return SessionTimelineSlice {
            start_ms: session_start_ms,
            end_ms: session_end_ms,
            ..Default::default()
        };
    }

    let mut points = Vec::with_capacity(sorted.len());
    let mut gap_spans = Vec::new();
    let mut segment_id: u32 = 0;

    for (idx, &s) in sorted.iter().enumerate() {
        if idx > 0 {
            let prev = sorted[idx - 1];
            let gap = s.ts_ms.saturating_sub(prev.ts_ms);
            if gap > TIMELINE_SHORT_GAP_MS {
                gap_spans.push(TimelineGapSpan {
                    start_ms: prev.ts_ms,
                    end_ms: s.ts_ms,
                    duration_mins: ((gap as f64) / 60_000.0).round().max(1.0) as u32,
                });
            }
            if should_split_timeline(prev, s) {
                segment_id = segment_id.saturating_add(1);
            }
        }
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
            mic_active: s.mic_active,
            left_in_ear: s.left_in_ear,
            right_in_ear: s.right_in_ear,
            precision: s.precision,
        });
    }

    let slope_notes = compute_session_slope_notes(&sorted, form_factor);

    SessionTimelineSlice {
        start_ms: session_start_ms,
        end_ms: session_end_ms,
        points,
        gap_spans,
        slope_notes,
    }
}

/// 在单次会话内提取纯净连续子区间的斜率标注（最多保留 3 个）
fn compute_session_slope_notes(
    sorted: &[&BatterySample],
    form_factor: FormFactor,
) -> Vec<TimelineSlopeNote> {
    if sorted.len() < 2 {
        return Vec::new();
    }
    let is_charging_of = |s: &BatterySample| match form_factor {
        FormFactor::OverEarSingle => s.charging_single,
        FormFactor::TwsWithCase => s.charging_left || s.charging_right,
    };
    let anchor_pct_of = |s: &BatterySample| -> Option<f64> {
        match form_factor {
            FormFactor::OverEarSingle => s.single.map(|v| v as f64),
            FormFactor::TwsWithCase => match (s.left, s.right) {
                (Some(l), Some(r)) => Some(l.max(r) as f64),
                (Some(l), None) => Some(l as f64),
                (None, Some(r)) => Some(r as f64),
                (None, None) => None,
            },
        }
    };

    // 先切出 (is_charging, profile) 一致的连续子段
    let mut runs: Vec<(bool, UsageProfile, usize, usize)> = Vec::new();
    let mut start = 0usize;
    let mut cur_key = (
        is_charging_of(sorted[0]),
        classify_sample_profile(sorted[0]),
    );
    for i in 1..sorted.len() {
        let key = (
            is_charging_of(sorted[i]),
            classify_sample_profile(sorted[i]),
        );
        let gap = sorted[i].ts_ms.saturating_sub(sorted[i - 1].ts_ms);
        if key != cur_key || gap > TIMELINE_SHORT_GAP_MS {
            runs.push((cur_key.0, cur_key.1, start, i - 1));
            start = i;
            cur_key = key;
        }
    }
    runs.push((cur_key.0, cur_key.1, start, sorted.len() - 1));

    let min_span = if runs.len() == 1 {
        SLOPE_NOTE_SINGLE_RUN_MIN_SPAN_MS
    } else {
        SLOPE_NOTE_MIN_SPAN_MS
    };

    let mut notes = Vec::new();
    for (is_chg, prof, st_idx, end_idx) in runs {
        if end_idx <= st_idx {
            continue;
        }
        let slice = &sorted[st_idx..=end_idx];
        let start_ms = slice[0].ts_ms;
        let end_ms = slice[slice.len() - 1].ts_ms;
        let dur_ms = end_ms.saturating_sub(start_ms);
        if dur_ms < min_span {
            continue;
        }
        let rate_val = if is_chg {
            let mins = (dur_ms as f64) / 60_000.0;
            let gain = match form_factor {
                FormFactor::OverEarSingle => gain_between(slice.iter().map(|p| p.single)),
                FormFactor::TwsWithCase => {
                    let gl = gain_between(slice.iter().map(|p| p.left)).unwrap_or(0);
                    let gr = gain_between(slice.iter().map(|p| p.right)).unwrap_or(0);
                    Some(gl.max(gr))
                }
            }
            .unwrap_or(0);
            if mins > 0.0 && gain > 0 {
                let r = (gain as f64) / (mins / 10.0);
                (r <= MAX_VALID_CHARGE_RATE_PER_10MIN).then_some(r)
            } else {
                None
            }
        } else {
            compute_subrun_drain_rate(slice, form_factor)
        };
        let Some(rate_value) = rate_val else {
            continue;
        };
        let mid_idx = (st_idx + end_idx) / 2;
        let mid_ms = start_ms + dur_ms / 2;
        let anchor_pct = anchor_pct_of(sorted[mid_idx])
            .or_else(|| anchor_pct_of(slice[0]))
            .unwrap_or(50.0);
        notes.push(TimelineSlopeNote {
            start_ms,
            end_ms,
            mid_ms,
            anchor_pct,
            profile: prof,
            is_charge: is_chg,
            rate_value,
        });
    }

    // 优先保留时长最长的最多 3 个标注，再按时间顺序排列
    if notes.len() > MAX_SLOPE_NOTES {
        notes.sort_by_key(|n| std::cmp::Reverse(n.end_ms.saturating_sub(n.start_ms)));
        notes.truncate(MAX_SLOPE_NOTES);
        notes.sort_by_key(|n| n.start_ms);
    }
    notes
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
        // 统一过滤疑似多点连接假待机与无合法速率样本，避免次数/时长与中位数口径分裂
        let eligible: Vec<&BatterySession> = group
            .into_iter()
            .filter(|s| {
                !(profile == UsageProfile::ConnectedIdle
                    && s.diagnosis_tags
                        .contains(&SessionDiagnosisTag::SuspectedMultipointIdle))
            })
            .filter(|s| s.drain_rate_pct_per_hour.is_some())
            .collect();
        let mut rates: Vec<f64> = eligible
            .iter()
            .filter_map(|s| s.drain_rate_pct_per_hour)
            .collect();
        let Some(med_rate) = median(&mut rates) else {
            continue;
        };
        if med_rate <= 0.0 {
            continue;
        }
        // `median` 已对 `rates` 升序排序
        let (p25, p75) = if rates.len() < 3 {
            (med_rate, med_rate)
        } else {
            (percentile(&rates, 0.25), percentile(&rates, 0.75))
        };
        let total_ms: u64 = eligible.iter().map(|s| s.duration_ms).sum();
        stats.push(ProfileBatteryStat {
            profile,
            median_drain_pct_per_hour: med_rate,
            p25_drain_pct_per_hour: p25,
            p75_drain_pct_per_hour: p75,
            estimated_full_hours: 100.0 / med_rate,
            session_count: eligible.len() as u32,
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
        // 若设备有佩戴检测，仅统计双耳同时在耳占比 ≥ 70% 的会话
        if !s
            .dual_ear_wear_ratio
            .map(|r| r >= EAR_BALANCE_MIN_DUAL_WEAR_RATIO)
            .unwrap_or(true)
        {
            continue;
        }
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
        insufficient_samples: count < BALANCE_MIN_SESSIONS,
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
                && !(s.profile == UsageProfile::ConnectedIdle
                    && s.diagnosis_tags
                        .contains(&SessionDiagnosisTag::SuspectedMultipointIdle))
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

/// 供设备选择器使用的轻量聚合指标（跳过时间线、碎片、趋势与充电盒消耗计算）
#[derive(Debug, Clone, PartialEq)]
pub struct DeviceSummaryMetrics {
    pub valid_session_count: u32,
    pub primary_profile: Option<UsageProfile>,
    pub primary_estimated_hours: Option<f64>,
    pub balance_severity: Option<EarBalanceSeverity>,
}

/// 轻量计算单台设备在指定时间范围内的摘要指标（供 `BatteryStore::list_devices` 使用）
pub fn build_device_summary_metrics(
    meta: &BatteryDeviceMeta,
    all_samples: &[BatterySample],
    archived_sessions: &[BatterySession],
    range: BatteryTimeRange,
    now_ms: u64,
) -> DeviceSummaryMetrics {
    let sorted_refs = prepare_sorted_refs(all_samples);
    let (extracted, _) = extract_sessions_and_fragments_sorted(
        &sorted_refs,
        meta.form_factor,
        &meta.excluded_session_starts,
        false,
    );
    let all_sessions = merge_sessions(archived_sessions, &extracted, &meta.excluded_session_starts);
    let range_start_ms = range_start_ms_for(range, now_ms);
    let valid_discharge: Vec<&BatterySession> = all_sessions
        .iter()
        .filter(|s| {
            s.start_ms >= range_start_ms
                && s.kind == SessionKind::Discharge
                && s.is_valid
                && !s.excluded
        })
        .collect();

    let (_, primary_stat) = compute_profile_stats(&valid_discharge);
    let balance_severity = if meta.form_factor == FormFactor::TwsWithCase {
        compute_ear_balance(&valid_discharge)
            .filter(|b| b.sample_sessions >= BALANCE_MIN_SESSIONS)
            .map(|b| b.severity)
    } else {
        None
    };

    DeviceSummaryMetrics {
        valid_session_count: valid_discharge.len() as u32,
        primary_profile: primary_stat.as_ref().map(|p| p.profile),
        primary_estimated_hours: primary_stat.as_ref().map(|p| p.estimated_full_hours),
        balance_severity,
    }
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

    let sorted_refs = prepare_sorted_refs(all_samples);
    let (extracted, raw_fragments) =
        extract_sessions_and_fragments_sorted(&sorted_refs, form_factor, excluded, true);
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

    let mut case_costs: Vec<f64> = in_range_sessions
        .iter()
        .filter(|s| s.kind == SessionKind::Charge && s.is_valid && !s.excluded)
        .filter_map(|s| s.case_charge_cost_pct_per_full)
        .collect();
    let case_pct_per_full_charge = median(&mut case_costs);

    let mut short_fragments: Vec<BatteryFragment> = raw_fragments
        .into_iter()
        .filter(|f| f.start_ms >= range_start_ms)
        .collect();
    short_fragments.reverse();

    let (trend, anchor_profile) = compute_trend(&all_sessions, baseline_reset_ms);
    let trend_profile = anchor_profile.or_else(|| primary_stat.as_ref().map(|p| p.profile));
    let weekly_trend = compute_weekly_trend(&valid_discharge, trend_profile);

    let total_listening_mins: u64 = valid_discharge
        .iter()
        .filter(|s| s.profile != UsageProfile::ConnectedIdle)
        .map(|s| s.duration_ms / 60_000)
        .sum();
    let total_valid_sessions = valid_discharge.len() as u32;

    let last_known_point = find_last_known_point(&sorted_refs, range_start_ms, now_ms);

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
        timeline: Vec::new(),
        weekly_trend,
        sessions: sessions_desc,
        case_pct_per_full_charge,
        short_fragments,
        last_known_point,
    }
}

/// 基于当前实时电量、实时工况与历史报告计算顶部「此刻状态」预计剩余时长（绝不编造无依据数据）
pub fn compute_live_estimate(
    input: &LiveBatteryInput,
    report: &BatteryReport,
) -> LiveBatteryEstimate {
    let live_profile = if input.mic_active {
        UsageProfile::CallMic
    } else if input.audio_active {
        match input.anc_mode.as_ref() {
            Some(AncMode::NoiseCancellation) | Some(AncMode::Custom(_)) => UsageProfile::AudioAnc,
            Some(AncMode::Transparency) => UsageProfile::AudioTransparency,
            Some(AncMode::Adaptive) => UsageProfile::AudioAdaptive,
            Some(AncMode::Off) | None => UsageProfile::AudioOff,
        }
    } else {
        UsageProfile::ConnectedIdle
    };

    let (effective_pct, bottleneck_side) = match input.form_factor {
        FormFactor::OverEarSingle => {
            let pct = if input.battery.charging_single {
                None
            } else {
                input.battery.single
            };
            (pct, None)
        }
        FormFactor::TwsWithCase => {
            let l = (!input.battery.charging_left)
                .then_some(input.battery.left)
                .flatten();
            let r = (!input.battery.charging_right)
                .then_some(input.battery.right)
                .flatten();
            match (l, r) {
                (Some(lv), Some(rv)) => {
                    let side = if lv < rv {
                        Some(FasterDrainSide::Left)
                    } else if rv < lv {
                        Some(FasterDrainSide::Right)
                    } else {
                        report
                            .balance
                            .as_ref()
                            .filter(|b| {
                                !b.insufficient_samples
                                    && b.faster_side != FasterDrainSide::Balanced
                            })
                            .map(|b| b.faster_side)
                    };
                    (Some(lv.min(rv)), side)
                }
                (Some(lv), None) => (Some(lv), Some(FasterDrainSide::Left)),
                (None, Some(rv)) => (Some(rv), Some(FasterDrainSide::Right)),
                (None, None) => (None, None),
            }
        }
    };

    let find_stat = |p: UsageProfile| report.profile_stats.iter().find(|s| s.profile == p);

    let (chosen_stat, is_fallback_profile) = if let Some(exact) = find_stat(live_profile) {
        (Some(exact), false)
    } else if live_profile == UsageProfile::ConnectedIdle {
        // 连接待机无样本时，尝试当前降噪模式对应的听音工况作为参考回退
        let anc_prof = match input.anc_mode.as_ref() {
            Some(AncMode::NoiseCancellation) | Some(AncMode::Custom(_)) => {
                Some(UsageProfile::AudioAnc)
            }
            Some(AncMode::Transparency) => Some(UsageProfile::AudioTransparency),
            Some(AncMode::Adaptive) => Some(UsageProfile::AudioAdaptive),
            Some(AncMode::Off) => Some(UsageProfile::AudioOff),
            None => None,
        };
        if let Some(st) = anc_prof.and_then(find_stat) {
            (Some(st), true)
        } else if let Some(p) = report.primary_stat.as_ref() {
            (Some(p), true)
        } else if let Some(m) = find_stat(UsageProfile::Mixed) {
            (Some(m), true)
        } else {
            (report.profile_stats.first(), true)
        }
    } else if let Some(p) = report.primary_stat.as_ref() {
        (Some(p), true)
    } else if let Some(m) = find_stat(UsageProfile::Mixed) {
        (Some(m), true)
    } else {
        (report.profile_stats.first(), true)
    };

    let estimated_remaining_mins = match (effective_pct, chosen_stat) {
        (Some(pct), Some(st)) if st.median_drain_pct_per_hour > 0.0 => {
            Some(((pct as f64) / st.median_drain_pct_per_hour * 60.0).round() as u32)
        }
        _ => None,
    };

    // 仅当存在真实 CallMic 样本且当前不处于通话中时给出切换通话备选参考
    let call_remaining_mins = if live_profile != UsageProfile::CallMic {
        match (effective_pct, find_stat(UsageProfile::CallMic)) {
            (Some(pct), Some(call_st)) if call_st.median_drain_pct_per_hour > 0.0 => {
                Some(((pct as f64) / call_st.median_drain_pct_per_hour * 60.0).round() as u32)
            }
            _ => None,
        }
    } else {
        None
    };

    // 仅在积累过有效盒充消耗比后计算可补电次数，否则隐藏
    let case_full_charges_left = if input.form_factor == FormFactor::TwsWithCase {
        match (input.battery.case_box, report.case_pct_per_full_charge) {
            (Some(cb), Some(cost)) if cost > 0.0 => Some(((cb as f64) / cost) as f32),
            _ => None,
        }
    } else {
        None
    };

    LiveBatteryEstimate {
        live_profile,
        estimated_remaining_mins,
        is_fallback_profile: chosen_stat.is_some() && is_fallback_profile,
        call_remaining_mins,
        bottleneck_side,
        case_full_charges_left,
        used_profile: chosen_stat.map(|s| s.profile),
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
                profile_breakdown: vec![],
                diagnosis_tags: vec![],
                dual_ear_wear_ratio: None,
                dominant_profile_ratio: 1.0,
                case_charge_cost_pct_per_full: None,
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

    #[test]
    fn v1旧版json反序列化完全向后兼容() {
        let old_session_json = r#"{
            "start_ms": 0, "end_ms": 1800000, "duration_ms": 1800000,
            "kind": "Discharge", "profile": "AudioAnc",
            "start_left": 90, "start_right": 90, "start_case_box": 80, "start_single": null,
            "end_left": 80, "end_right": 78, "end_case_box": 80, "end_single": null,
            "drop_left": 10, "drop_right": 12, "drop_single": null,
            "gain_left": null, "gain_right": null, "gain_single": null,
            "drain_rate_pct_per_hour": 22.0, "left_drain_rate": 20.0, "right_drain_rate": 24.0,
            "charge_rate_pct_per_10min": null, "is_valid": true, "sample_count": 4
        }"#;
        let s: BatterySession = serde_json::from_str(old_session_json).unwrap();
        assert!(s.profile_breakdown.is_empty());
        assert!(s.diagnosis_tags.is_empty());
        assert_eq!(s.dual_ear_wear_ratio, None);
        assert_eq!(s.dominant_profile_ratio, 0.0);
        assert_eq!(s.case_charge_cost_pct_per_full, None);

        let old_point_json = r#"{
            "ts_ms": 0, "segment_id": 0, "left": 90, "right": 90, "case_box": 80, "single": null,
            "charging_left": false, "charging_right": false, "charging_case": false, "charging_single": false,
            "anc_mode": "NoiseCancellation", "audio_active": true, "precision": "Exact1Pct"
        }"#;
        let p: BatteryTimelinePoint = serde_json::from_str(old_point_json).unwrap();
        assert!(!p.mic_active);
        assert_eq!(p.left_in_ear, None);
        assert_eq!(p.right_in_ear, None);

        let old_stat_json = r#"{
            "profile": "AudioAnc", "median_drain_pct_per_hour": 18.5,
            "estimated_full_hours": 5.4, "session_count": 4, "total_duration_mins": 240
        }"#;
        let st: ProfileBatteryStat = serde_json::from_str(old_stat_json).unwrap();
        assert_eq!(st.p25_drain_pct_per_hour, 0.0);
        assert_eq!(st.p75_drain_pct_per_hour, 0.0);

        let old_bal_json = r#"{
            "left_drain_pct_per_hour": 18.0, "right_drain_pct_per_hour": 20.0,
            "imbalance_pct": 10.0, "faster_side": "Right", "severity": "Mild", "sample_sessions": 2
        }"#;
        let bal: EarBalanceReport = serde_json::from_str(old_bal_json).unwrap();
        assert!(!bal.insufficient_samples);
    }

    #[test]
    fn 短暂停音三分钟去抖与七成主导门槛() {
        let t = 60_000u64;
        // 听歌 10m -> 暂停 2m -> 听歌 10m：2m 短暂停音应被归并入 AudioAnc，HighPurity 成立
        let debounced_samples = vec![
            tws_sample(
                0,
                Some(90),
                Some(90),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            tws_sample(
                10 * t,
                Some(87),
                Some(87),
                false,
                false,
                Some(AncMode::NoiseCancellation),
            ),
            tws_sample(
                12 * t,
                Some(86),
                Some(86),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            tws_sample(
                22 * t,
                Some(83),
                Some(83),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
        ];
        let s1 = extract_sessions(&debounced_samples, FormFactor::TwsWithCase, &[]);
        assert_eq!(s1.len(), 1);
        assert_eq!(s1[0].profile, UsageProfile::AudioAnc);
        assert!((s1[0].dominant_profile_ratio - 1.0).abs() < 0.01);
        assert!(s1[0]
            .diagnosis_tags
            .contains(&SessionDiagnosisTag::HighPurity));

        // 72% ANC + 28% 通透 => 达到 0.70 主导门槛，判定为 AudioAnc（而非 Mixed）
        let threshold_samples = vec![
            tws_sample(
                0,
                Some(90),
                Some(90),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            tws_sample(
                9 * t,
                Some(87),
                Some(87),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            tws_sample(
                18 * t,
                Some(84),
                Some(84),
                false,
                true,
                Some(AncMode::Transparency),
            ),
            tws_sample(
                25 * t,
                Some(81),
                Some(81),
                false,
                true,
                Some(AncMode::Transparency),
            ),
        ];
        let s2 = extract_sessions(&threshold_samples, FormFactor::TwsWithCase, &[]);
        assert_eq!(s2[0].profile, UsageProfile::AudioAnc);
        assert!((s2[0].dominant_profile_ratio - 0.72).abs() < 0.01);
        assert!(!s2[0]
            .diagnosis_tags
            .contains(&SessionDiagnosisTag::HighPurity));

        // 暂停 5m (> 3m) 不去抖：12m ANC + 5m 暂停 + 8m 通透 => 最高占比 12/25 = 48% < 70% => Mixed
        let mixed_samples = vec![
            tws_sample(
                0,
                Some(90),
                Some(90),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            tws_sample(
                12 * t,
                Some(86),
                Some(86),
                false,
                false,
                Some(AncMode::NoiseCancellation),
            ),
            tws_sample(
                17 * t,
                Some(85),
                Some(85),
                false,
                true,
                Some(AncMode::Transparency),
            ),
            tws_sample(
                25 * t,
                Some(82),
                Some(82),
                false,
                true,
                Some(AncMode::Transparency),
            ),
        ];
        let s3 = extract_sessions(&mixed_samples, FormFactor::TwsWithCase, &[]);
        assert_eq!(s3[0].profile, UsageProfile::Mixed);
    }

    #[test]
    fn 诊断标签_通话陡增_多点假待机隔离_单耳先离() {
        let t = 60_000u64;
        // 1. 通话斜率陡增
        let mut call_pt1 = tws_sample(
            10 * t,
            Some(87),
            Some(87),
            false,
            true,
            Some(AncMode::NoiseCancellation),
        );
        call_pt1.mic_active = true;
        let mut call_pt2 = tws_sample(
            20 * t,
            Some(81),
            Some(81),
            false,
            true,
            Some(AncMode::NoiseCancellation),
        );
        call_pt2.mic_active = true;
        let call_samples = vec![
            tws_sample(
                0,
                Some(90),
                Some(90),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            call_pt1,
            call_pt2,
        ];
        let sc = extract_sessions(&call_samples, FormFactor::TwsWithCase, &[]);
        assert!(sc[0]
            .diagnosis_tags
            .contains(&SessionDiagnosisTag::CallSlopeSpike));

        // 2. 疑似多点连接假待机（18%/h >= 14%/h，且不污染连接待机基线）
        let fake_idle = vec![
            tws_sample(0, Some(90), Some(90), false, false, Some(AncMode::Off)),
            tws_sample(10 * t, Some(87), Some(87), false, false, Some(AncMode::Off)),
            tws_sample(20 * t, Some(84), Some(84), false, false, Some(AncMode::Off)),
        ];
        let meta = make_meta(FormFactor::TwsWithCase);
        let r_idle = build_report(
            Some(&meta),
            &fake_idle,
            &[],
            BatteryTimeRange::Days7,
            30 * t,
            0,
        );
        assert!(r_idle.sessions[0]
            .diagnosis_tags
            .contains(&SessionDiagnosisTag::SuspectedMultipointIdle));
        assert!(r_idle
            .profile_stats
            .iter()
            .all(|p| p.profile != UsageProfile::ConnectedIdle));

        // 3. 单耳提前离线
        let early_off = vec![
            tws_sample(
                0,
                Some(90),
                Some(90),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            tws_sample(
                10 * t,
                Some(86),
                Some(86),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            tws_sample(
                20 * t,
                None,
                Some(82),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
        ];
        let se = extract_sessions(&early_off, FormFactor::TwsWithCase, &[]);
        assert!(se[0]
            .diagnosis_tags
            .contains(&SessionDiagnosisTag::SingleEarEarlyOffline));
    }

    #[test]
    fn 工况分位数与双耳佩戴过滤() {
        let meta = make_meta(FormFactor::TwsWithCase);
        let mk_sess = |day: u64, rate: f64, lr: f64, rr: f64, wear: Option<f64>| BatterySession {
            start_ms: day * MS_PER_DAY,
            end_ms: day * MS_PER_DAY + 3_600_000,
            duration_ms: 3_600_000,
            kind: SessionKind::Discharge,
            profile: UsageProfile::AudioAnc,
            start_left: Some(90),
            start_right: Some(90),
            start_case_box: Some(80),
            start_single: None,
            end_left: Some(70),
            end_right: Some(70),
            end_case_box: Some(80),
            end_single: None,
            drop_left: Some(20),
            drop_right: Some(20),
            drop_single: None,
            gain_left: None,
            gain_right: None,
            gain_single: None,
            drain_rate_pct_per_hour: Some(rate),
            left_drain_rate: Some(lr),
            right_drain_rate: Some(rr),
            charge_rate_pct_per_10min: None,
            is_valid: true,
            excluded: false,
            sample_count: 6,
            profile_breakdown: vec![],
            diagnosis_tags: vec![],
            dual_ear_wear_ratio: wear,
            dominant_profile_ratio: 1.0,
            case_charge_cost_pct_per_full: None,
        };

        // 2 个样本时 p25 == p75 == median 且 insufficient_samples == true
        let s2 = vec![
            mk_sess(1, 16.0, 16.0, 16.0, Some(0.9)),
            mk_sess(2, 20.0, 20.0, 20.0, Some(0.8)),
        ];
        let r2 = build_report(
            Some(&meta),
            &[],
            &s2,
            BatteryTimeRange::Days30,
            10 * MS_PER_DAY,
            0,
        );
        assert!((r2.profile_stats[0].p25_drain_pct_per_hour - 18.0).abs() < 0.01);
        assert!((r2.profile_stats[0].p75_drain_pct_per_hour - 18.0).abs() < 0.01);
        assert!(r2.balance.as_ref().unwrap().insufficient_samples);

        // 增加 1 个单耳佩戴占比 < 70% 的会话 -> 被双耳均衡过滤剔除，仍为 2 次不足样本
        let mut s3 = s2.clone();
        s3.push(mk_sess(3, 24.0, 10.0, 38.0, Some(0.5)));
        let r3 = build_report(
            Some(&meta),
            &[],
            &s3,
            BatteryTimeRange::Days30,
            10 * MS_PER_DAY,
            0,
        );
        assert!((r3.profile_stats[0].p25_drain_pct_per_hour - 18.0).abs() < 0.01);
        assert!((r3.profile_stats[0].p75_drain_pct_per_hour - 22.0).abs() < 0.01);
        assert_eq!(r3.balance.as_ref().unwrap().sample_sessions, 2);
        assert!(r3.balance.as_ref().unwrap().insufficient_samples);

        // 再加 1 个双耳在耳 90% 的会话 -> 满 3 次，insufficient_samples == false
        s3.push(mk_sess(4, 22.0, 21.0, 23.0, Some(0.9)));
        let r4 = build_report(
            Some(&meta),
            &[],
            &s3,
            BatteryTimeRange::Days30,
            10 * MS_PER_DAY,
            0,
        );
        assert_eq!(r4.balance.as_ref().unwrap().sample_sessions, 3);
        assert!(!r4.balance.as_ref().unwrap().insufficient_samples);
    }

    #[test]
    fn 会话时间轴切片透出字段_断档与斜率标注() {
        let t = 60_000u64;
        let mut p1 = tws_sample(
            0,
            Some(80),
            Some(78),
            false,
            true,
            Some(AncMode::NoiseCancellation),
        );
        p1.mic_active = false;
        p1.left_in_ear = Some(true);
        p1.right_in_ear = Some(true);
        let mut p2 = tws_sample(
            5 * t,
            Some(78),
            Some(76),
            false,
            true,
            Some(AncMode::NoiseCancellation),
        );
        p2.mic_active = true;
        p2.left_in_ear = Some(true);
        p2.right_in_ear = Some(false);
        let mut p3 = tws_sample(
            10 * t,
            Some(76),
            Some(74),
            false,
            true,
            Some(AncMode::NoiseCancellation),
        );
        p3.mic_active = true;
        let mut p4 = tws_sample(
            25 * t,
            Some(70),
            Some(68),
            false,
            true,
            Some(AncMode::NoiseCancellation),
        );
        p4.mic_active = true;

        let slice = build_session_timeline(&[p1, p2, p3, p4], 0, 25 * t, FormFactor::TwsWithCase);
        assert_eq!(slice.points.len(), 4);
        assert!(!slice.points[0].mic_active);
        assert!(slice.points[1].mic_active);
        assert_eq!(slice.points[1].right_in_ear, Some(false));
        assert_eq!(slice.gap_spans.len(), 1);
        assert_eq!(slice.gap_spans[0].duration_mins, 15);
    }

    #[test]
    fn 实时剩余估算诚实回退且不编造数据() {
        let meta = make_meta(FormFactor::TwsWithCase);
        let empty_report = build_report(Some(&meta), &[], &[], BatteryTimeRange::Days30, 0, 0);
        let input = LiveBatteryInput {
            battery: crate::model::BatteryInfo {
                left: Some(60),
                right: Some(50),
                case_box: Some(80),
                ..Default::default()
            },
            form_factor: FormFactor::TwsWithCase,
            precision: BatteryPrecision::Exact1Pct,
            audio_active: true,
            mic_active: false,
            anc_mode: Some(AncMode::NoiseCancellation),
        };

        let est_empty = compute_live_estimate(&input, &empty_report);
        assert_eq!(est_empty.live_profile, UsageProfile::AudioAnc);
        assert_eq!(est_empty.estimated_remaining_mins, None);
        assert_eq!(est_empty.call_remaining_mins, None);
        assert_eq!(est_empty.case_full_charges_left, None);
        assert_eq!(est_empty.bottleneck_side, Some(FasterDrainSide::Right));

        // 注入实测 AudioAnc（20%/h）与盒充消耗比（40% 满充一次），但不注入 CallMic
        let mut r = empty_report;
        r.profile_stats.push(ProfileBatteryStat {
            profile: UsageProfile::AudioAnc,
            median_drain_pct_per_hour: 20.0,
            p25_drain_pct_per_hour: 18.0,
            p75_drain_pct_per_hour: 22.0,
            estimated_full_hours: 5.0,
            session_count: 5,
            total_duration_mins: 300,
        });
        r.case_pct_per_full_charge = Some(40.0);
        let est = compute_live_estimate(&input, &r);
        assert_eq!(est.estimated_remaining_mins, Some(150)); // 50% / 20%/h = 2.5h = 150m
        assert!(!est.is_fallback_profile);
        assert_eq!(est.call_remaining_mins, None);
        assert!((est.case_full_charges_left.unwrap() - 2.0).abs() < 0.01);
    }

    #[test]
    fn 疑似多点假待机同时从计数与时长中剔除() {
        let meta = make_meta(FormFactor::TwsWithCase);
        let mk_idle = |day: u64, mins: u64, rate: f64, fake: bool| BatterySession {
            start_ms: day * MS_PER_DAY,
            end_ms: day * MS_PER_DAY + mins * 60_000,
            duration_ms: mins * 60_000,
            kind: SessionKind::Discharge,
            profile: UsageProfile::ConnectedIdle,
            start_left: Some(90),
            start_right: Some(90),
            start_case_box: None,
            start_single: None,
            end_left: Some(80),
            end_right: Some(80),
            end_case_box: None,
            end_single: None,
            drop_left: Some(10),
            drop_right: Some(10),
            drop_single: None,
            gain_left: None,
            gain_right: None,
            gain_single: None,
            drain_rate_pct_per_hour: Some(rate),
            left_drain_rate: Some(rate),
            right_drain_rate: Some(rate),
            charge_rate_pct_per_10min: None,
            is_valid: true,
            excluded: false,
            sample_count: 6,
            profile_breakdown: vec![],
            diagnosis_tags: if fake {
                vec![SessionDiagnosisTag::SuspectedMultipointIdle]
            } else {
                vec![]
            },
            dual_ear_wear_ratio: None,
            dominant_profile_ratio: 1.0,
            case_charge_cost_pct_per_full: None,
        };

        let sessions = vec![
            mk_idle(1, 30, 5.0, false),
            mk_idle(2, 40, 7.0, false),
            mk_idle(3, 60, 18.0, true),
            mk_idle(4, 60, 20.0, true),
        ];
        let report = build_report(
            Some(&meta),
            &[],
            &sessions,
            BatteryTimeRange::Days30,
            10 * MS_PER_DAY,
            0,
        );
        let idle_stat = report
            .profile_stats
            .iter()
            .find(|s| s.profile == UsageProfile::ConnectedIdle)
            .unwrap();
        assert_eq!(idle_stat.session_count, 2);
        assert_eq!(idle_stat.total_duration_mins, 70);
        assert!((idle_stat.median_drain_pct_per_hour - 6.0).abs() < 0.01);
        assert_eq!(report.trend.current_sessions, 2);
    }

    #[test]
    fn 报告跳过全量时间线并准确填充_last_known_point_且轻量摘要口径一致() {
        let meta = make_meta(FormFactor::TwsWithCase);
        let t = 60_000u64;
        let mut disconnect = tws_sample(36 * t, None, None, false, false, None);
        disconnect.connected = false;
        disconnect.case_box = None;
        let mut sleep = tws_sample(37 * t, None, None, false, false, None);
        sleep.event_kind = SampleEventKind::SystemSleep;
        sleep.precision = BatteryPrecision::None;
        sleep.case_box = None;

        // 故意乱序输入，验证单次排序与单趟提取会话/碎片的正确性
        let samples = vec![
            sleep,
            tws_sample(
                20 * t,
                Some(80),
                Some(78),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            // 与前段间隔 13 分钟（> SESSION_MAX_GAP_MS）的极短 1 分钟碎片（应归入 short_fragments）
            tws_sample(
                34 * t,
                Some(79),
                Some(77),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            tws_sample(
                33 * t,
                Some(80),
                Some(78),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            disconnect,
            tws_sample(
                0,
                Some(90),
                Some(90),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            tws_sample(
                10 * t,
                Some(85),
                Some(84),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
        ];

        let report = build_report(
            Some(&meta),
            &samples,
            &[],
            BatteryTimeRange::Days30,
            40 * t,
            1024,
        );
        // P0-2: build_report 不再生成整条全量时间线
        assert!(report.timeline.is_empty());
        // last_known_point 应指向最后一条已连接且带电量的样本（34*t），跳过断连与休眠事件
        let last = report.last_known_point.expect("应填充 last_known_point");
        assert_eq!(last.ts_ms, 34 * t);
        assert_eq!(last.left, Some(79));
        assert_eq!(last.right, Some(77));
        // 短碎片应与单趟提取一致
        assert_eq!(report.short_fragments.len(), 1);
        assert_eq!(report.short_fragments[0].start_ms, 33 * t);
        assert_eq!(report.short_fragments[0].end_ms, 34 * t);

        // 轻量设备摘要应与完整报告字段口径完全一致
        let metrics =
            build_device_summary_metrics(&meta, &samples, &[], BatteryTimeRange::Days30, 40 * t);
        assert_eq!(metrics.valid_session_count, report.total_valid_sessions);
        assert_eq!(
            metrics.primary_profile,
            report.primary_stat.as_ref().map(|p| p.profile)
        );
        assert_eq!(
            metrics.primary_estimated_hours,
            report.primary_stat.as_ref().map(|p| p.estimated_full_hours)
        );
    }

    #[test]
    fn last_known_point跳过未来时间戳样本() {
        let meta = make_meta(FormFactor::TwsWithCase);
        let t = 60_000u64;
        let now_ms = 30 * t;
        let samples = vec![
            tws_sample(
                10 * t,
                Some(88),
                Some(86),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            tws_sample(
                25 * t,
                Some(82),
                Some(80),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
            // 未来时间戳样本（> now_ms），应被跳过
            tws_sample(
                45 * t,
                Some(50),
                Some(48),
                false,
                true,
                Some(AncMode::NoiseCancellation),
            ),
        ];

        let report = build_report(
            Some(&meta),
            &samples,
            &[],
            BatteryTimeRange::Days30,
            now_ms,
            0,
        );
        let last = report
            .last_known_point
            .expect("应返回 <= now_ms 的最新有效点");
        assert_eq!(last.ts_ms, 25 * t);
        assert_eq!(last.left, Some(82));
        assert_eq!(last.right, Some(80));
    }

    #[test]
    fn 轻量摘要与完整报告在排除会话与双耳均衡样本门槛边界口径一致() {
        let mut meta = make_meta(FormFactor::TwsWithCase);
        let mk_sess = |day: u64, lr: f64, rr: f64| BatterySession {
            start_ms: day * MS_PER_DAY,
            end_ms: day * MS_PER_DAY + 3_600_000,
            duration_ms: 3_600_000,
            kind: SessionKind::Discharge,
            profile: UsageProfile::AudioAnc,
            start_left: Some(90),
            start_right: Some(90),
            start_case_box: Some(80),
            start_single: None,
            end_left: Some(75),
            end_right: Some(65),
            end_case_box: Some(80),
            end_single: None,
            drop_left: Some(15),
            drop_right: Some(25),
            drop_single: None,
            gain_left: None,
            gain_right: None,
            gain_single: None,
            drain_rate_pct_per_hour: Some((lr + rr) / 2.0),
            left_drain_rate: Some(lr),
            right_drain_rate: Some(rr),
            charge_rate_pct_per_10min: None,
            is_valid: true,
            excluded: false,
            sample_count: 6,
            profile_breakdown: vec![],
            diagnosis_tags: vec![],
            dual_ear_wear_ratio: Some(0.9),
            dominant_profile_ratio: 1.0,
            case_charge_cost_pct_per_full: None,
        };

        let now_ms = 10 * MS_PER_DAY;

        // 1. 仅 2 条有效会话（< BALANCE_MIN_SESSIONS=3）：摘要 balance_severity 为 None，报告标记 insufficient_samples
        let s2 = vec![mk_sess(1, 15.0, 25.0), mk_sess(2, 15.0, 25.0)];
        let r2 = build_report(Some(&meta), &[], &s2, BatteryTimeRange::Days30, now_ms, 0);
        let m2 = build_device_summary_metrics(&meta, &[], &s2, BatteryTimeRange::Days30, now_ms);
        assert_eq!(m2.valid_session_count, r2.total_valid_sessions);
        assert_eq!(m2.valid_session_count, 2);
        assert!(r2.balance.as_ref().unwrap().insufficient_samples);
        assert_eq!(m2.balance_severity, None);

        // 2. 满 3 条有效会话：摘要 balance_severity 与报告 severity 一致（Noticeable）
        let mut s3 = s2;
        s3.push(mk_sess(3, 15.0, 25.0));
        let r3 = build_report(Some(&meta), &[], &s3, BatteryTimeRange::Days30, now_ms, 0);
        let m3 = build_device_summary_metrics(&meta, &[], &s3, BatteryTimeRange::Days30, now_ms);
        assert_eq!(m3.valid_session_count, r3.total_valid_sessions);
        assert_eq!(m3.valid_session_count, 3);
        assert_eq!(
            m3.primary_profile,
            r3.primary_stat.as_ref().map(|p| p.profile)
        );
        assert_eq!(
            m3.primary_estimated_hours,
            r3.primary_stat.as_ref().map(|p| p.estimated_full_hours)
        );
        assert!(!r3.balance.as_ref().unwrap().insufficient_samples);
        assert_eq!(m3.balance_severity, Some(EarBalanceSeverity::Noticeable));
        assert_eq!(m3.balance_severity, r3.balance.as_ref().map(|b| b.severity));

        // 3. 排除其中 1 条后回落到 2 条：摘要与报告同步排除，balance_severity 回退为 None
        meta.excluded_session_starts = vec![3 * MS_PER_DAY];
        let r3_excl = build_report(Some(&meta), &[], &s3, BatteryTimeRange::Days30, now_ms, 0);
        let m3_excl =
            build_device_summary_metrics(&meta, &[], &s3, BatteryTimeRange::Days30, now_ms);
        assert_eq!(m3_excl.valid_session_count, r3_excl.total_valid_sessions);
        assert_eq!(m3_excl.valid_session_count, 2);
        assert!(r3_excl.balance.as_ref().unwrap().insufficient_samples);
        assert_eq!(m3_excl.balance_severity, None);
    }
}
