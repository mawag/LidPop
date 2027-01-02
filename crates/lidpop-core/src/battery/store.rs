//! 电池历史采样与会话归档本地存储（按设备 MAC 目录拆分：`meta.json` / `summary.json` / `samples-YYYY-MM.jsonl`）。

use super::analyzer::{
    build_device_summary_metrics, build_report, build_session_timeline, compute_live_estimate,
    extract_sessions, merge_sessions,
};
use super::{
    format_iso8601_utc, mac_to_slug, year_month_from_ms, BatteryDeviceMeta, BatteryDeviceSummary,
    BatteryExportFormat, BatteryReport, BatterySample, BatterySampleInput, BatterySource,
    BatterySummaryCache, BatteryTimeRange, LiveBatteryEstimate, LiveBatteryInput, SampleEventKind,
    SessionTimelineSlice, HEARTBEAT_INTERVAL_MS, MS_PER_DAY, RAW_RETENTION_DAYS,
};
use serde::Serialize;
use std::collections::HashMap;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

/// 同进程原子写临时文件递增序号，避免多线程并发写同一目标路径发生临时文件名冲突
static ATOMIC_TMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// `meta.json` 定时刷盘间隔（5 分钟），减少高频写入
const META_FLUSH_INTERVAL_MS: u64 = 5 * 60 * 1000;

#[derive(Debug, thiserror::Error)]
pub enum BatteryStoreError {
    #[error("Battery store I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("Battery store JSON error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("Invalid MAC address for battery store: {0}")]
    InvalidMac(String),
}

#[derive(Debug, Serialize)]
struct ExportPayload<'a> {
    meta: &'a Option<BatteryDeviceMeta>,
    report: &'a BatteryReport,
    samples: &'a [BatterySample],
}

pub struct BatteryStore {
    base_dir: PathBuf,
    last_samples: HashMap<String, BatterySample>,
    meta_cache: HashMap<String, BatteryDeviceMeta>,
    last_meta_flush_ms: HashMap<String, u64>,
    pruned_months: HashMap<String, (i32, u32)>,
}

/// 原子写入文本文件：同目录写临时文件并 sync_all 后 rename，避免中断导致原文件截断损坏
fn atomic_write_string(path: &Path, content: &str) -> Result<(), BatteryStoreError> {
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir)?;
    }
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("data.json");
    let seq = ATOMIC_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_path = path.with_file_name(format!(".{file_name}.tmp.{}.{seq}", std::process::id()));
    let write_res = (|| -> std::io::Result<()> {
        let mut file = fs::File::create(&tmp_path)?;
        file.write_all(content.as_bytes())?;
        file.sync_all()?;
        Ok(())
    })();
    if let Err(e) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(e.into());
    }
    if let Err(e) = fs::rename(&tmp_path, path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(e.into());
    }
    Ok(())
}

impl BatteryStore {
    pub fn new(base_dir: PathBuf) -> Self {
        Self {
            base_dir,
            last_samples: HashMap::new(),
            meta_cache: HashMap::new(),
            last_meta_flush_ms: HashMap::new(),
            pruned_months: HashMap::new(),
        }
    }

    fn device_dir(&self, slug: &str) -> PathBuf {
        self.base_dir.join(slug)
    }

    fn meta_path(&self, slug: &str) -> PathBuf {
        self.device_dir(slug).join("meta.json")
    }

    fn summary_path(&self, slug: &str) -> PathBuf {
        self.device_dir(slug).join("summary.json")
    }

    fn samples_path(&self, slug: &str, year: i32, month: u32) -> PathBuf {
        self.device_dir(slug)
            .join(format!("samples-{year:04}-{month:02}.jsonl"))
    }

    fn parse_ym_from_filename(name: &str) -> Option<(i32, u32)> {
        let rest = name.strip_prefix("samples-")?.strip_suffix(".jsonl")?;
        let (y, m) = rest.split_once('-')?;
        let year: i32 = y.parse().ok()?;
        let month: u32 = m.parse().ok()?;
        if !(1..=12).contains(&month) {
            return None;
        }
        Some((year, month))
    }

    fn load_meta_from_disk(&self, slug: &str) -> Option<BatteryDeviceMeta> {
        let path = self.meta_path(slug);
        let raw = fs::read_to_string(path).ok()?;
        serde_json::from_str(&raw).ok()
    }

    fn load_meta(&self, slug: &str) -> Option<BatteryDeviceMeta> {
        self.meta_cache
            .get(slug)
            .cloned()
            .or_else(|| self.load_meta_from_disk(slug))
    }

    fn save_meta(&mut self, slug: &str, meta: &BatteryDeviceMeta) -> Result<(), BatteryStoreError> {
        let serialized = serde_json::to_string_pretty(meta)?;
        atomic_write_string(&self.meta_path(slug), &serialized)?;
        self.meta_cache.insert(slug.to_string(), meta.clone());
        Ok(())
    }

    fn load_summary(&self, slug: &str) -> BatterySummaryCache {
        let path = self.summary_path(slug);
        fs::read_to_string(path)
            .ok()
            .and_then(|raw| serde_json::from_str(&raw).ok())
            .unwrap_or_default()
    }

    fn save_summary(
        &self,
        slug: &str,
        summary: &BatterySummaryCache,
    ) -> Result<(), BatteryStoreError> {
        let serialized = serde_json::to_string_pretty(summary)?;
        atomic_write_string(&self.summary_path(slug), &serialized)?;
        Ok(())
    }

    fn append_sample_line(
        &self,
        slug: &str,
        sample: &BatterySample,
    ) -> Result<(), BatteryStoreError> {
        let dir = self.device_dir(slug);
        fs::create_dir_all(&dir)?;
        let (year, month) = year_month_from_ms(sample.ts_ms);
        let path = self.samples_path(slug, year, month);
        let mut file = OpenOptions::new().create(true).append(true).open(path)?;
        let line = serde_json::to_string(sample)?;
        writeln!(file, "{line}")?;
        Ok(())
    }

    fn read_samples_file(path: &Path) -> Vec<BatterySample> {
        let Ok(content) = fs::read_to_string(path) else {
            return Vec::new();
        };
        content
            .lines()
            .filter(|l| !l.trim().is_empty())
            .filter_map(|l| serde_json::from_str::<BatterySample>(l).ok())
            .collect()
    }

    fn load_all_samples(&self, slug: &str) -> Vec<BatterySample> {
        self.load_samples_in_ym_range(slug, None)
    }

    fn load_samples_in_ym_range(
        &self,
        slug: &str,
        ym_range: Option<((i32, u32), (i32, u32))>,
    ) -> Vec<BatterySample> {
        let dir = self.device_dir(slug);
        let Ok(entries) = fs::read_dir(dir) else {
            return Vec::new();
        };
        let mut files: Vec<(i32, u32, PathBuf)> = entries
            .filter_map(|e| e.ok())
            .filter_map(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                let (y, m) = Self::parse_ym_from_filename(&name)?;
                if let Some((start_ym, end_ym)) = ym_range {
                    if (y, m) < start_ym || (y, m) > end_ym {
                        return None;
                    }
                }
                Some((y, m, e.path()))
            })
            .collect();
        files.sort_by_key(|(y, m, _)| (*y, *m));

        let mut all = Vec::new();
        for (_, _, path) in files {
            all.extend(Self::read_samples_file(&path));
        }
        all.sort_by_key(|s| s.ts_ms);
        all
    }

    fn dir_storage_bytes(&self, slug: &str) -> u64 {
        let dir = self.device_dir(slug);
        let Ok(entries) = fs::read_dir(dir) else {
            return 0;
        };
        entries
            .filter_map(|e| e.ok())
            .filter_map(|e| e.metadata().ok())
            .filter(|m| m.is_file())
            .map(|m| m.len())
            .sum()
    }

    /// 归档早于 180 天截止月份的整月原始文件，将已结算会话并入 `summary.json` 后删除旧文件
    pub fn prune_old_months_for_device(
        &mut self,
        slug: &str,
        now_ms: u64,
    ) -> Result<u32, BatteryStoreError> {
        let cutoff_ms = now_ms.saturating_sub((RAW_RETENTION_DAYS as u64) * MS_PER_DAY);
        let cutoff_ym = year_month_from_ms(cutoff_ms);
        let dir = self.device_dir(slug);
        let Ok(entries) = fs::read_dir(&dir) else {
            return Ok(0);
        };
        let mut expired: Vec<PathBuf> = entries
            .filter_map(|e| e.ok())
            .filter_map(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                let ym = Self::parse_ym_from_filename(&name)?;
                (ym < cutoff_ym).then_some(e.path())
            })
            .collect();
        if expired.is_empty() {
            return Ok(0);
        }
        expired.sort();

        let meta = self.load_meta(slug);
        let form_factor = meta
            .as_ref()
            .map(|m| m.form_factor)
            .unwrap_or(crate::model::FormFactor::TwsWithCase);
        let excluded = meta
            .as_ref()
            .map(|m| m.excluded_session_starts.as_slice())
            .unwrap_or(&[]);

        let mut summary = self.load_summary(slug);
        let mut archived_samples = Vec::new();
        for path in &expired {
            archived_samples.extend(Self::read_samples_file(path));
        }
        let newly_settled = extract_sessions(&archived_samples, form_factor, excluded);
        summary.archived_sessions =
            merge_sessions(&summary.archived_sessions, &newly_settled, excluded);
        self.save_summary(slug, &summary)?;

        let mut removed = 0u32;
        for path in expired {
            if fs::remove_file(path).is_ok() {
                removed += 1;
            }
        }
        Ok(removed)
    }

    /// 记录一条已配对设备的电池观测样本（带语义去重与 5 分钟心跳）
    pub fn record_sample(
        &mut self,
        input: BatterySampleInput,
        enabled: bool,
    ) -> Result<bool, BatteryStoreError> {
        if !enabled {
            return Ok(false);
        }
        let slug = mac_to_slug(&input.mac);
        if slug.is_empty() {
            return Err(BatteryStoreError::InvalidMac(input.mac));
        }

        let mut sample = BatterySample {
            ts_ms: input.ts_ms,
            event_kind: SampleEventKind::StateChange,
            source: input.source,
            precision: input.precision,
            connected: input.connected,
            left: input.battery.left,
            right: input.battery.right,
            case_box: input.battery.case_box,
            single: input.battery.single,
            charging_left: input.battery.charging_left,
            charging_right: input.battery.charging_right,
            charging_case: input.battery.charging_case,
            charging_single: input.battery.charging_single,
            audio_active: input.audio_active,
            mic_active: input.mic_active,
            anc_mode: input.anc_mode,
            left_in_ear: input.wear.as_ref().and_then(|w| w.left_in_ear),
            right_in_ear: input.wear.as_ref().and_then(|w| w.right_in_ear),
        };

        // 仅允许「已连接 -> 已断开」状态跳变写入无电量的断连边界标记，用于切分 <12 分钟的短重连会话
        let prev_connected = self
            .last_samples
            .get(&slug)
            .map(|p| p.connected && !p.is_system_event())
            .unwrap_or(false);
        let is_disconnect_boundary = !sample.connected && prev_connected;

        // 过滤无电量且非系统事件、非断连边界的空快照
        if !sample.has_battery() && !sample.is_system_event() && !is_disconnect_boundary {
            return Ok(false);
        }

        if let Some(prev) = self.last_samples.get(&slug) {
            if !prev.is_system_event() && prev.same_semantic_state(&sample) {
                if input.connected
                    && input.ts_ms.saturating_sub(prev.ts_ms) >= HEARTBEAT_INTERVAL_MS
                {
                    sample.event_kind = SampleEventKind::Heartbeat;
                } else {
                    return Ok(false);
                }
            }
        }

        self.append_sample_line(&slug, &sample)?;
        self.last_samples.insert(slug.clone(), sample);

        // 更新 meta.json（先命中内存缓存，仅在首次、元数据变化或距上次落盘超过 5 分钟时写盘）
        if !self.meta_cache.contains_key(&slug) {
            if let Some(disk_meta) = self.load_meta_from_disk(&slug) {
                self.meta_cache.insert(slug.clone(), disk_meta);
            }
        }
        let norm_mac = crate::store::normalize_mac(&input.mac);
        let existing_meta = self.meta_cache.get(&slug).cloned();
        let need_flush = match (&existing_meta, self.last_meta_flush_ms.get(&slug)) {
            (None, _) => true,
            (Some(m), last_flush) => {
                m.name != input.name
                    || m.brand != input.brand
                    || m.model_id != input.model_id
                    || m.form_factor != input.form_factor
                    || last_flush
                        .map(|t| input.ts_ms.saturating_sub(*t) >= META_FLUSH_INTERVAL_MS)
                        .unwrap_or(true)
            }
        };
        if need_flush {
            let meta = match existing_meta {
                Some(mut m) => {
                    m.mac = norm_mac;
                    m.name = input.name;
                    m.brand = input.brand;
                    m.model_id = input.model_id;
                    m.form_factor = input.form_factor;
                    m.last_seen_ms = m.last_seen_ms.max(input.ts_ms);
                    m
                }
                None => BatteryDeviceMeta {
                    mac: norm_mac,
                    name: input.name,
                    brand: input.brand,
                    model_id: input.model_id,
                    form_factor: input.form_factor,
                    first_seen_ms: input.ts_ms,
                    last_seen_ms: input.ts_ms,
                    baseline_reset_ms: None,
                    excluded_session_starts: vec![],
                },
            };
            self.save_meta(&slug, &meta)?;
            self.last_meta_flush_ms.insert(slug.clone(), input.ts_ms);
        } else if let Some(m) = self.meta_cache.get_mut(&slug) {
            m.last_seen_ms = m.last_seen_ms.max(input.ts_ms);
        }

        // 每月触发一次旧月度 JSONL 归档与清理
        let cur_ym = year_month_from_ms(input.ts_ms);
        if self.pruned_months.get(&slug) != Some(&cur_ym) {
            let _ = self.prune_old_months_for_device(&slug, input.ts_ms);
            self.pruned_months.insert(slug, cur_ym);
        }

        Ok(true)
    }

    /// 向当前已连接的已知设备写入系统休眠 / 唤醒边界事件
    pub fn record_system_event(
        &mut self,
        kind: SampleEventKind,
        ts_ms: u64,
        enabled: bool,
    ) -> Result<(), BatteryStoreError> {
        if !enabled
            || !matches!(
                kind,
                SampleEventKind::SystemSleep | SampleEventKind::SystemWake
            )
        {
            return Ok(());
        }
        let targets: Vec<String> = self
            .last_samples
            .iter()
            .filter(|(_, s)| s.connected || s.is_system_event())
            .filter(|(_, s)| s.event_kind != kind)
            .map(|(slug, _)| slug.clone())
            .collect();

        for slug in targets {
            let marker = BatterySample {
                ts_ms,
                event_kind: kind,
                source: BatterySource::SystemEvent,
                precision: super::BatteryPrecision::None,
                connected: false,
                left: None,
                right: None,
                case_box: None,
                single: None,
                charging_left: false,
                charging_right: false,
                charging_case: false,
                charging_single: false,
                audio_active: false,
                mic_active: false,
                anc_mode: None,
                left_in_ear: None,
                right_in_ear: None,
            };
            self.append_sample_line(&slug, &marker)?;
            self.last_samples.insert(slug, marker);
        }
        Ok(())
    }

    /// 列出所有存在电池历史记录的已配对设备摘要（默认按最近 30 天统计）
    pub fn list_devices(&self, now_ms: u64) -> Vec<BatteryDeviceSummary> {
        let Ok(entries) = fs::read_dir(&self.base_dir) else {
            return Vec::new();
        };
        let mut list = Vec::new();
        for entry in entries.filter_map(|e| e.ok()) {
            if !entry.file_type().map(|t| t.is_dir()).unwrap_or(false) {
                continue;
            }
            let slug = entry.file_name().to_string_lossy().into_owned();
            let Some(meta) = self.load_meta(&slug) else {
                continue;
            };
            let samples = self.load_all_samples(&slug);
            let summary = self.load_summary(&slug);
            let storage_bytes = self.dir_storage_bytes(&slug);
            let metrics = build_device_summary_metrics(
                &meta,
                &samples,
                &summary.archived_sessions,
                BatteryTimeRange::Days30,
                now_ms,
            );
            list.push(BatteryDeviceSummary {
                mac: meta.mac,
                name: meta.name,
                brand: meta.brand,
                model_id: meta.model_id,
                form_factor: meta.form_factor,
                sample_count: samples.len() as u64,
                valid_session_count: metrics.valid_session_count,
                storage_bytes,
                primary_profile: metrics.primary_profile,
                primary_estimated_hours: metrics.primary_estimated_hours,
                balance_severity: metrics.balance_severity,
                last_seen_ms: meta.last_seen_ms,
            });
        }
        list.sort_by_key(|b| std::cmp::Reverse(b.last_seen_ms));
        list
    }

    /// 获取指定设备的电池分析报告
    pub fn get_report(&self, mac: &str, range: BatteryTimeRange, now_ms: u64) -> BatteryReport {
        let slug = mac_to_slug(mac);
        let meta = self.load_meta(&slug);
        let samples = self.load_all_samples(&slug);
        let summary = self.load_summary(&slug);
        let storage_bytes = self.dir_storage_bytes(&slug);
        build_report(
            meta.as_ref(),
            &samples,
            &summary.archived_sessions,
            range,
            now_ms,
            storage_bytes,
        )
    }

    /// 按单个会话区间切片，返回紧密四轨时间点、短断档虚线桥与斜率标注（仅加载该会话涉及的月份文件）
    pub fn get_session_timeline(
        &self,
        mac: &str,
        session_start_ms: u64,
        session_end_ms: u64,
    ) -> SessionTimelineSlice {
        let slug = mac_to_slug(mac);
        let meta = self.load_meta(&slug);
        let form_factor = meta
            .as_ref()
            .map(|m| m.form_factor)
            .unwrap_or(crate::model::FormFactor::TwsWithCase);
        let start_ym = year_month_from_ms(session_start_ms);
        let end_ym = year_month_from_ms(session_end_ms.max(session_start_ms));
        let samples = self.load_samples_in_ym_range(&slug, Some((start_ym, end_ym)));
        build_session_timeline(&samples, session_start_ms, session_end_ms, form_factor)
    }

    /// 基于当前实时电量与历史分析报告估算顶部「此刻状态」预计剩余时长
    pub fn estimate_live_battery(
        &self,
        mac: &str,
        input: &LiveBatteryInput,
        range: BatteryTimeRange,
        now_ms: u64,
    ) -> LiveBatteryEstimate {
        let report = self.get_report(mac, range, now_ms);
        compute_live_estimate(input, &report)
    }

    /// 一次读盘同时计算完整报告与实时剩余估算，避免界面刷新时重复加载全部月度 JSONL；
    /// 当设备离线（`live_input` 为 `None`）且报告含 `last_known_point` 时，直接基于最后已知读数计算离线参考估算。
    pub fn get_report_with_live(
        &self,
        mac: &str,
        range: BatteryTimeRange,
        live_input: Option<&LiveBatteryInput>,
        now_ms: u64,
    ) -> (BatteryReport, Option<LiveBatteryEstimate>) {
        let report = self.get_report(mac, range, now_ms);
        let live = if let Some(input) = live_input {
            Some(compute_live_estimate(input, &report))
        } else {
            report.last_known_point.as_ref().map(|last| {
                let form_factor = report
                    .meta
                    .as_ref()
                    .map(|m| m.form_factor)
                    .unwrap_or(crate::model::FormFactor::TwsWithCase);
                let offline_input = LiveBatteryInput {
                    battery: crate::model::BatteryInfo {
                        left: last.left,
                        right: last.right,
                        case_box: last.case_box,
                        single: last.single,
                        charging_left: last.charging_left,
                        charging_right: last.charging_right,
                        charging_case: last.charging_case,
                        charging_single: last.charging_single,
                    },
                    form_factor,
                    precision: last.precision,
                    audio_active: false,
                    mic_active: false,
                    anc_mode: None,
                };
                compute_live_estimate(&offline_input, &report)
            })
        };
        (report, live)
    }

    /// 重置设备个人基线起点
    pub fn reset_baseline(&mut self, mac: &str, now_ms: u64) -> Result<(), BatteryStoreError> {
        let slug = mac_to_slug(mac);
        let Some(mut meta) = self.load_meta(&slug) else {
            return Err(BatteryStoreError::InvalidMac(mac.to_string()));
        };
        meta.baseline_reset_ms = Some(now_ms);
        self.save_meta(&slug, &meta)
    }

    /// 排除或恢复某次放电会话
    pub fn set_session_excluded(
        &mut self,
        mac: &str,
        start_ms: u64,
        excluded: bool,
    ) -> Result<(), BatteryStoreError> {
        let slug = mac_to_slug(mac);
        let Some(mut meta) = self.load_meta(&slug) else {
            return Err(BatteryStoreError::InvalidMac(mac.to_string()));
        };
        if excluded {
            if !meta.excluded_session_starts.contains(&start_ms) {
                meta.excluded_session_starts.push(start_ms);
                meta.excluded_session_starts.sort_unstable();
            }
        } else {
            meta.excluded_session_starts.retain(|&ts| ts != start_ms);
        }
        self.save_meta(&slug, &meta)
    }

    /// 删除指定设备的全部电池采集历史
    pub fn clear_device(&mut self, mac: &str) -> Result<(), BatteryStoreError> {
        let slug = mac_to_slug(mac);
        if slug.is_empty() {
            return Err(BatteryStoreError::InvalidMac(mac.to_string()));
        }
        let dir = self.device_dir(&slug);
        if dir.exists() {
            fs::remove_dir_all(dir)?;
        }
        self.last_samples.remove(&slug);
        self.meta_cache.remove(&slug);
        self.last_meta_flush_ms.remove(&slug);
        self.pruned_months.remove(&slug);
        Ok(())
    }

    /// 导出指定设备的完整历史数据（CSV 或 pretty JSON）
    pub fn export_device(
        &self,
        mac: &str,
        format: BatteryExportFormat,
        now_ms: u64,
    ) -> Result<String, BatteryStoreError> {
        let slug = mac_to_slug(mac);
        let meta = self.load_meta(&slug);
        let samples = self.load_all_samples(&slug);
        let summary = self.load_summary(&slug);
        let storage_bytes = self.dir_storage_bytes(&slug);
        let report = build_report(
            meta.as_ref(),
            &samples,
            &summary.archived_sessions,
            BatteryTimeRange::All,
            now_ms,
            storage_bytes,
        );

        match format {
            BatteryExportFormat::Json => Ok(serde_json::to_string_pretty(&ExportPayload {
                meta: &meta,
                report: &report,
                samples: &samples,
            })?),
            BatteryExportFormat::Csv => {
                let mut out = String::from(
                    "timestamp_utc,ts_ms,event_kind,source,precision,connected,left,right,case_box,single,charging_left,charging_right,charging_case,charging_single,audio_active,mic_active,anc_mode,left_in_ear,right_in_ear\n",
                );
                let opt_u8 = |v: Option<u8>| v.map(|x| x.to_string()).unwrap_or_default();
                let opt_bool = |v: Option<bool>| v.map(|x| x.to_string()).unwrap_or_default();
                for s in samples {
                    let anc = s.anc_mode.map(|m| format!("{m:?}")).unwrap_or_default();
                    out.push_str(&format!(
                        "{},{},{:?},{:?},{:?},{},{},{},{},{},{},{},{},{},{},{},{},{},{}\n",
                        format_iso8601_utc(s.ts_ms),
                        s.ts_ms,
                        s.event_kind,
                        s.source,
                        s.precision,
                        s.connected,
                        opt_u8(s.left),
                        opt_u8(s.right),
                        opt_u8(s.case_box),
                        opt_u8(s.single),
                        s.charging_left,
                        s.charging_right,
                        s.charging_case,
                        s.charging_single,
                        s.audio_active,
                        s.mic_active,
                        anc,
                        opt_bool(s.left_in_ear),
                        opt_bool(s.right_in_ear),
                    ));
                }
                Ok(out)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::battery::BatteryPrecision;
    use crate::model::{AncMode, BatteryInfo, FormFactor};

    fn tmp_dir(tag: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!("lidpop-bat-store-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&p);
        p
    }

    fn mk_input(ts_ms: u64, single: u8, audio: bool) -> BatterySampleInput {
        BatterySampleInput {
            mac: "00:BB:43:11:22:33".into(),
            name: "Beats Test".into(),
            brand: "apple".into(),
            model_id: Some("0x1720".into()),
            form_factor: FormFactor::OverEarSingle,
            ts_ms,
            source: BatterySource::NativeIops,
            precision: BatteryPrecision::Exact1Pct,
            connected: true,
            battery: BatteryInfo {
                single: Some(single),
                ..Default::default()
            },
            audio_active: audio,
            mic_active: false,
            anc_mode: Some(AncMode::NoiseCancellation),
            wear: None,
        }
    }

    #[test]
    fn 语义去重_五分钟心跳_与开关拦截() {
        let dir = tmp_dir("heartbeat");
        let mut store = BatteryStore::new(dir.clone());
        let base = 1_797_921_000_000u64;

        // 关闭时不写盘
        assert!(!store
            .record_sample(mk_input(base, 80, true), false)
            .unwrap());
        assert!(store.list_devices(base).is_empty());

        // 首条写入
        assert!(store.record_sample(mk_input(base, 80, true), true).unwrap());
        // 同状态 4 分钟内跳过
        assert!(!store
            .record_sample(mk_input(base + 4 * 60_000, 80, true), true)
            .unwrap());
        // 同状态满 5 分钟落一条心跳
        assert!(store
            .record_sample(mk_input(base + 5 * 60_000, 80, true), true)
            .unwrap());
        // 电量变化立即落盘
        assert!(store
            .record_sample(mk_input(base + 6 * 60_000, 79, true), true)
            .unwrap());

        let report = store.get_report(
            "00:bb:43:11:22:33",
            BatteryTimeRange::Days7,
            base + 10 * 60_000,
        );
        assert_eq!(report.sample_count, 3);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn 跨月归档180天旧文件并保留历史会话() {
        let dir = tmp_dir("archive");
        let mut store = BatteryStore::new(dir.clone());
        // 2026-01-15T00:00:00Z
        let jan = 1_768_435_200_000u64;
        // 2026-12-22T00:00:00Z（超过 180 天）
        let dec = 1_797_897_600_000u64;

        assert!(store.record_sample(mk_input(jan, 90, true), true).unwrap());
        assert!(store
            .record_sample(mk_input(jan + 10 * 60_000, 87, true), true)
            .unwrap());
        assert!(store
            .record_sample(mk_input(jan + 20 * 60_000, 83, true), true)
            .unwrap());
        assert!(store
            .record_sample(mk_input(jan + 30 * 60_000, 80, true), true)
            .unwrap());
        // 写入 12 月样本触发自动归档 1 月份 JSONL
        assert!(store.record_sample(mk_input(dec, 75, true), true).unwrap());

        let slug = mac_to_slug("00:bb:43:11:22:33");
        assert!(!store.samples_path(&slug, 2026, 1).exists());
        assert!(store.samples_path(&slug, 2026, 12).exists());
        assert!(store.summary_path(&slug).exists());

        let report = store.get_report("00:bb:43:11:22:33", BatteryTimeRange::All, dec + 60_000);
        assert_eq!(report.total_valid_sessions, 1);
        assert_eq!(report.sample_count, 1); // 仅剩 12 月份 1 条原始点，但历史会话保留
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn 导出_csv_json_与清理单设备() {
        let dir = tmp_dir("export");
        let mut store = BatteryStore::new(dir.clone());
        let base = 1_797_921_000_000u64;
        store.record_sample(mk_input(base, 85, true), true).unwrap();

        let csv = store
            .export_device("00:bb:43:11:22:33", BatteryExportFormat::Csv, base)
            .unwrap();
        assert!(csv.starts_with("timestamp_utc,ts_ms,event_kind"));
        assert!(csv.contains("2026-12-22T06:30:00Z"));
        assert!(csv.contains(",85,"));

        let json = store
            .export_device("00:bb:43:11:22:33", BatteryExportFormat::Json, base)
            .unwrap();
        assert!(json.contains("\"Beats Test\""));

        store.clear_device("00:bb:43:11:22:33").unwrap();
        assert!(store.list_devices(base).is_empty());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn 双耳样本不足三次时不暴露均衡告警摘要() {
        let dir = tmp_dir("balance-min-sessions");
        let mut store = BatteryStore::new(dir.clone());
        let base = 1_797_921_000_000u64;

        let mk_tws = |ts_ms: u64, left: u8, right: u8| BatterySampleInput {
            mac: "11:22:33:44:55:66".into(),
            name: "TWS Test".into(),
            brand: "xiaomi".into(),
            model_id: Some("0x506C".into()),
            form_factor: FormFactor::TwsWithCase,
            ts_ms,
            source: BatterySource::ControlChannel,
            precision: BatteryPrecision::Exact1Pct,
            connected: true,
            battery: BatteryInfo {
                left: Some(left),
                right: Some(right),
                case_box: Some(80),
                ..Default::default()
            },
            audio_active: true,
            mic_active: false,
            anc_mode: Some(AncMode::NoiseCancellation),
            wear: None,
        };

        // 写入 3 段各 30 分钟且间隔 2 小时以上的双耳放电会话（故意制造显著差异）
        let add_session = |store: &mut BatteryStore, offset_ms: u64| {
            let s = base + offset_ms;
            store.record_sample(mk_tws(s, 90, 90), true).unwrap();
            store
                .record_sample(mk_tws(s + 10 * 60_000, 88, 82), true)
                .unwrap();
            store
                .record_sample(mk_tws(s + 20 * 60_000, 86, 74), true)
                .unwrap();
            store
                .record_sample(mk_tws(s + 30 * 60_000, 84, 66), true)
                .unwrap();
        };

        add_session(&mut store, 0);
        add_session(&mut store, 2 * 3_600_000);
        let s2 = store.list_devices(base + 4 * 3_600_000);
        assert_eq!(s2.len(), 1);
        assert_eq!(s2[0].valid_session_count, 2);
        assert!(s2[0].balance_severity.is_none());

        add_session(&mut store, 4 * 3_600_000);
        let s3 = store.list_devices(base + 6 * 3_600_000);
        assert_eq!(s3.len(), 1);
        assert_eq!(s3[0].valid_session_count, 3);
        assert!(s3[0].balance_severity.is_some());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn 断连空快照切分短重连会话且时间轴按月切片() {
        let dir = tmp_dir("disconnect-boundary");
        let mut store = BatteryStore::new(dir.clone());
        let base = 1_797_921_000_000u64;

        // 第一段 20 分钟放电会话
        assert!(store.record_sample(mk_input(base, 90, true), true).unwrap());
        assert!(store
            .record_sample(mk_input(base + 10 * 60_000, 86, true), true)
            .unwrap());
        assert!(store
            .record_sample(mk_input(base + 20 * 60_000, 82, true), true)
            .unwrap());

        // 21 分钟时断开连接（无电量空快照），随后重复断连应被去重拦截
        let mut disconnect = mk_input(base + 21 * 60_000, 0, false);
        disconnect.connected = false;
        disconnect.battery = BatteryInfo::default();
        disconnect.precision = BatteryPrecision::None;
        assert!(store.record_sample(disconnect.clone(), true).unwrap());
        disconnect.ts_ms = base + 22 * 60_000;
        assert!(!store.record_sample(disconnect, true).unwrap());

        // 仅 5 分钟后（< 12m SESSION_MAX_GAP_MS）重新连接并开始第二段 20 分钟放电
        let s2 = base + 26 * 60_000;
        assert!(store.record_sample(mk_input(s2, 82, true), true).unwrap());
        assert!(store
            .record_sample(mk_input(s2 + 10 * 60_000, 78, true), true)
            .unwrap());
        assert!(store
            .record_sample(mk_input(s2 + 20 * 60_000, 74, true), true)
            .unwrap());

        let report = store.get_report(
            "00:bb:43:11:22:33",
            BatteryTimeRange::Days7,
            s2 + 30 * 60_000,
        );
        assert_eq!(report.total_valid_sessions, 2);

        let first_session = report.sessions.last().unwrap();
        let slice = store.get_session_timeline(
            "00:bb:43:11:22:33",
            first_session.start_ms,
            first_session.end_ms,
        );
        assert_eq!(slice.points.len(), 3);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn 离线_get_report_with_live_单次读盘返回参考估算且原子写不留临时文件() {
        let dir = tmp_dir("offline-live-and-cache");
        let mut store = BatteryStore::new(dir.clone());
        let base = 1_797_921_000_000u64;

        // 写入一段有效 30 分钟放电（90 -> 80，20%/h）
        assert!(store.record_sample(mk_input(base, 90, true), true).unwrap());
        assert!(store
            .record_sample(mk_input(base + 10 * 60_000, 87, true), true)
            .unwrap());
        assert!(store
            .record_sample(mk_input(base + 20 * 60_000, 83, true), true)
            .unwrap());
        assert!(store
            .record_sample(mk_input(base + 30 * 60_000, 80, true), true)
            .unwrap());

        // 验证 meta_cache 命中且无残留 .tmp 临时文件
        let slug = mac_to_slug("00:bb:43:11:22:33");
        assert!(store.meta_cache.contains_key(&slug));
        let entries: Vec<String> = fs::read_dir(store.device_dir(&slug))
            .unwrap()
            .filter_map(|e| e.ok())
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        assert!(!entries.iter().any(|name| name.contains(".tmp.")));

        // 离线态传入 live_input = None，应直接基于 last_known_point (80%) 计算参考剩余（4h = 240m）
        let (report, live) = store.get_report_with_live(
            "00:bb:43:11:22:33",
            BatteryTimeRange::Days7,
            None,
            base + 40 * 60_000,
        );
        assert!(report.timeline.is_empty());
        assert_eq!(
            report.last_known_point.as_ref().and_then(|p| p.single),
            Some(80)
        );
        let est = live.expect("离线时应直接从 last_known_point 生成参考估算");
        assert_eq!(est.estimated_remaining_mins, Some(240));
        assert!(est.is_fallback_profile);

        // 验证 reset_baseline / set_session_excluded 同步更新 meta_cache
        store
            .reset_baseline("00:bb:43:11:22:33", base + 50 * 60_000)
            .unwrap();
        assert_eq!(
            store
                .meta_cache
                .get(&slug)
                .and_then(|m| m.baseline_reset_ms),
            Some(base + 50 * 60_000)
        );
        store
            .set_session_excluded("00:bb:43:11:22:33", base, true)
            .unwrap();
        assert_eq!(
            store
                .meta_cache
                .get(&slug)
                .map(|m| m.excluded_session_starts.clone()),
            Some(vec![base])
        );
        store.clear_device("00:bb:43:11:22:33").unwrap();
        assert!(!store.meta_cache.contains_key(&slug));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn 超出时间范围时_last_known_point_与离线估算均返回_none_且旧报告json向后兼容() {
        let dir = tmp_dir("out-of-range-and-compat");
        let mut store = BatteryStore::new(dir.clone());
        let base = 1_797_921_000_000u64;
        assert!(store.record_sample(mk_input(base, 85, true), true).unwrap());

        // 10 天后按 Days7 查询：范围内无样本，last_known_point 与离线估算均应为 None
        let (report, live) = store.get_report_with_live(
            "00:bb:43:11:22:33",
            BatteryTimeRange::Days7,
            None,
            base + 10 * MS_PER_DAY,
        );
        assert!(report.last_known_point.is_none());
        assert!(live.is_none());

        // 旧版不含 last_known_point 字段的 BatteryReport JSON 仍可正常反序列化
        let mut val = serde_json::to_value(&report).unwrap();
        val.as_object_mut().unwrap().remove("last_known_point");
        let decoded: BatteryReport = serde_json::from_value(val).unwrap();
        assert!(decoded.last_known_point.is_none());

        // 同文件多线程并发原子写不应冲突、不损坏 JSON 且不残留 .tmp 文件
        let target = dir.join("concurrent.json");
        let mut handles = Vec::new();
        for i in 0..8u32 {
            let p = target.clone();
            handles.push(std::thread::spawn(move || {
                for j in 0..10u32 {
                    let payload = format!(r#"{{"worker":{i},"iter":{j}}}"#);
                    atomic_write_string(&p, &payload).unwrap();
                }
            }));
        }
        for h in handles {
            h.join().unwrap();
        }
        let final_raw = fs::read_to_string(&target).unwrap();
        let parsed: serde_json::Value = serde_json::from_str(&final_raw).unwrap();
        assert!(parsed.get("worker").is_some());
        let leftovers: Vec<String> = fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .filter(|name| name.contains(".tmp."))
            .collect();
        assert!(leftovers.is_empty());

        let _ = fs::remove_dir_all(&dir);
    }
}
