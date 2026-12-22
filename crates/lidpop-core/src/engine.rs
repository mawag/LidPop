//! 近场防抖状态机与广播事件合并。
//!
//! 所有时间推进由调用方显式传入（`pkt.timestamp_ms` 或 `tick(now_ms)`），不依赖系统时钟，
//! 这样真机录制的 JSONL 可以确定性地离线回放校准。

use crate::config::AppConfig;
use crate::driver::{AdvertisementInfo, DriverRegistry, StatePatch};
use crate::model::{
    BatteryInfo, ConnectionState, DismissReason, EngineEvent, HeadphoneState, RawBlePacket,
    RawBlePacketLite,
};
use crate::store::normalize_mac;
use log::{debug, info};
use std::collections::{HashMap, HashSet, VecDeque};

/// 同一个 peripheral_id 在这个时间内的多次事件视为同一次广播拆分，不重复计包
const SAME_PERIPHERAL_MERGE_MS: u64 = 10;
/// 同一个逻辑设备（如 Redmi 的 3 个 ID）在这个时间内只记 1 个防抖样本
const SAME_DEVICE_SAMPLE_GAP_MS: u64 = 20;
/// 离场判定的协议下限（毫秒）。
///
/// 蓝牙规范里广播间隔的上限是 10.24s，设备发了广播、但我们隔了 10s 才收到下一个包是正常现象
/// （真机日志里 Beats Studio Pro 戴着使用时最大间隔 10.2s）。所以"静默多久算离场"不能低于
/// 这个上界再加一半余量，否则正在使用的设备会被误判成离场，随后又被当成新到场而重复弹窗。
/// 配置里的 `absence_reset_secs` 低于它时按它算，这样旧配置文件里存的 7 秒也不会再踩坑。
const PROTOCOL_MIN_ABSENCE_MS: u64 = 15_000;
/// 软离场后彻底回收设备轨迹及去重表的静默时长（毫秒），避免长期驻留内存，
/// 同时保证短时信号遮挡不会丢失 `last_lid_open` / `classic_mac` 等记忆
const TRACK_HARD_EVICT_MS: u64 = 5 * 60 * 1000;
/// 逐包 debug 日志只记录不弱于这个值的包，太远的设备对弹窗判断没意义，还会把日志刷爆
const DEBUG_PACKET_MIN_RSSI: i16 = -80;
/// 两次广播间隔超过这个值就记一条 debug，用来分析"广播稀疏导致误判离场"
const DEBUG_GAP_LOG_MS: u64 = 3000;
/// 单路电量从有值跳为 None 时，连续几次才真正清空（防蓝牙广播瞬态毛刺）
const BATTERY_NONE_CONFIRM_COUNT: u8 = 3;
/// 主广播源在此时间窗内活跃时，忽略副广播源的电量与开合盖状态（防止副耳滞后缓存回滚）
const SECONDARY_SOURCE_FALLBACK_MS: u64 = 3000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DebouncePhase {
    Idle,
    PendingConfirm,
    PopupActive {
        shown_at_ms: u64,
    },
    Cooldown {
        started_at_ms: u64,
    },
    /// 本轮在场期间已弹窗并完成冷却，静默锁定直到设备离场或明确关盖
    Latched,
}

struct DeviceTrack {
    state: HeadphoneState,
    /// 当前记录的名称是否来自广播显式名，防止后续不含名称的包用型号兜底名将其覆写
    has_explicit_name: bool,
    phase: DebouncePhase,
    /// 当前是否处于在场态（软离场后置 false，UI 不再展示，但短时保留轨迹记忆防误弹）
    present: bool,
    /// 最近计入防抖窗口的时间戳与 RSSI
    window: VecDeque<(u64, i16)>,
    last_sample_counted_ms: Option<u64>,
    last_lid_open: Option<bool>,
    last_lid_counter: Option<u8>,
    last_primary_battery_ms: Option<u64>,
    /// 分别记录 left / right / case_box / single 连续收到 None 的次数
    missing_bat_ticks: [u8; 4],
}

/// 单路电量平滑合并：有值直接更新并清零缺失计数；瞬时 None 连续达到阈值才清空
fn merge_battery_field(
    cur: &mut Option<u8>,
    cur_chg: &mut bool,
    incoming: Option<u8>,
    incoming_chg: bool,
    missing_ticks: &mut u8,
) {
    if incoming.is_some() {
        *cur = incoming;
        *cur_chg = incoming_chg;
        *missing_ticks = 0;
    } else if cur.is_some() {
        *missing_ticks = missing_ticks.saturating_add(1);
        if *missing_ticks >= BATTERY_NONE_CONFIRM_COUNT {
            *cur = None;
            *cur_chg = false;
        }
    }
}

impl DeviceTrack {
    fn from_adv(info: AdvertisementInfo, ts: u64, config: &AppConfig) -> Self {
        let connection = connection_from_adv(&info, config);
        let primary_ms = if info.is_primary_battery_source {
            Some(ts)
        } else {
            None
        };
        let has_explicit_name = info.has_explicit_name;
        Self {
            state: HeadphoneState {
                id: info.device_id,
                name: info.name,
                brand: info.brand,
                model_id: info.model_id,
                connection,
                rssi: info.rssi,
                lid_open: info.lid_open,
                battery: info.battery,
                wear: info.wear,
                noise_control: None,
                toggles: vec![],
                capabilities: info.capabilities,
                animation_path: None,
                last_seen_ms: ts,
                classic_mac: info.classic_mac,
                connected_host_tail: info.connected_host_tail,
            },
            has_explicit_name,
            phase: DebouncePhase::Idle,
            present: true,
            window: VecDeque::new(),
            last_sample_counted_ms: None,
            last_lid_open: info.lid_open,
            last_lid_counter: info.lid_counter,
            last_primary_battery_ms: primary_ms,
            missing_bat_ticks: [0; 4],
        }
    }

    fn merge_battery_smoothed(&mut self, incoming: BatteryInfo) {
        let b = &mut self.state.battery;
        merge_battery_field(
            &mut b.left,
            &mut b.charging_left,
            incoming.left,
            incoming.charging_left,
            &mut self.missing_bat_ticks[0],
        );
        merge_battery_field(
            &mut b.right,
            &mut b.charging_right,
            incoming.right,
            incoming.charging_right,
            &mut self.missing_bat_ticks[1],
        );
        merge_battery_field(
            &mut b.case_box,
            &mut b.charging_case,
            incoming.case_box,
            incoming.charging_case,
            &mut self.missing_bat_ticks[2],
        );
        merge_battery_field(
            &mut b.single,
            &mut b.charging_single,
            incoming.single,
            incoming.charging_single,
            &mut self.missing_bat_ticks[3],
        );
    }

    fn allows_secondary_update(&self, ts: u64) -> bool {
        self.last_primary_battery_ms
            .map(|last| ts.saturating_sub(last) >= SECONDARY_SOURCE_FALLBACK_MS)
            .unwrap_or(true)
    }

    fn merge_adv(&mut self, info: AdvertisementInfo, ts: u64, config: &AppConfig) {
        if info.has_explicit_name || !self.has_explicit_name {
            self.state.name = info.name;
            self.has_explicit_name = info.has_explicit_name;
        }
        self.state.rssi = info.rssi;
        let accept_primary_fields =
            info.is_primary_battery_source || self.allows_secondary_update(ts);
        if info.lid_open.is_some() && accept_primary_fields {
            self.state.lid_open = info.lid_open;
        }
        if info.is_primary_battery_source {
            self.merge_battery_smoothed(info.battery);
            self.last_primary_battery_ms = Some(ts);
        } else if self.allows_secondary_update(ts) {
            self.merge_battery_smoothed(info.battery);
        }
        if info.wear.is_some() {
            self.state.wear = info.wear;
        }
        // 保留已拿到的真实 MAC 和主机尾号，不要被不含这些字段的包刷成 None
        if info.classic_mac.is_some() {
            self.state.classic_mac = info.classic_mac;
        }
        if info.connected_host_tail.is_some() {
            self.state.connected_host_tail = info.connected_host_tail;
        }
        self.state.connection = match self.state.connected_host_tail {
            Some(tail) if config.local_host_mac_tail == Some(tail) => ConnectionState::Connected,
            _ => ConnectionState::NearbyAdvertised,
        };
        self.state.last_seen_ms = ts;
    }
}

fn connection_from_adv(info: &AdvertisementInfo, config: &AppConfig) -> ConnectionState {
    match info.connected_host_tail {
        Some(tail) if config.local_host_mac_tail == Some(tail) => ConnectionState::Connected,
        _ => ConnectionState::NearbyAdvertised,
    }
}

pub struct ProximityEngine {
    config: AppConfig,
    registry: DriverRegistry,
    tracks: HashMap<String, DeviceTrack>,
    /// 记录每个 peripheral_id 上次到达时刻，合并 btleplug 同毫秒拆分事件
    last_peripheral_ts: HashMap<String, u64>,
    /// 已绑定到本机配对设备的蓝牙指纹集合：带开盖信号的已绑定耳机开盖直接触发弹窗，不卡近场阈值
    bound_device_ids: HashSet<String>,
}

impl ProximityEngine {
    pub fn new(config: AppConfig, registry: DriverRegistry) -> Self {
        Self {
            config,
            registry,
            tracks: HashMap::new(),
            last_peripheral_ts: HashMap::new(),
            bound_device_ids: HashSet::new(),
        }
    }

    pub fn with_builtins(config: AppConfig) -> Self {
        Self::new(config, DriverRegistry::with_builtins())
    }

    /// 同步已绑定设备 ID 集合：对已绑定且带明确开盖信号的耳机，开盖直接触发弹窗，不再卡近场 RSSI 阈值
    pub fn set_bound_device_ids(&mut self, ids: impl IntoIterator<Item = String>) {
        self.bound_device_ids = ids.into_iter().collect();
    }

    /// 实际生效的离场静默阈值（毫秒）：配置值与协议下限取大
    fn effective_absence_ms(&self) -> u64 {
        ((self.config.proximity.absence_reset_secs as u64) * 1000).max(PROTOCOL_MIN_ABSENCE_MS)
    }

    pub fn update_config(&mut self, config: AppConfig) {
        info!("引擎配置已更新: {:?}", config.proximity);
        self.config = config;
    }

    pub fn config(&self) -> &AppConfig {
        &self.config
    }

    pub fn devices(&self) -> Vec<HeadphoneState> {
        let mut v: Vec<_> = self
            .tracks
            .values()
            .filter(|t| t.present)
            .map(|t| t.state.clone())
            .collect();
        v.sort_by(|a, b| a.id.cmp(&b.id));
        v
    }

    pub fn handle_packet(&mut self, pkt: &RawBlePacket) -> Vec<EngineEvent> {
        let mut events = Vec::new();
        if self.config.emit_diagnostic_packets {
            events.push(EngineEvent::DiagnosticPacket {
                raw: RawBlePacketLite::from(pkt),
            });
        }

        let Some(info) = self.registry.parse_advertisement(pkt) else {
            return events;
        };
        let ts = pkt.timestamp_ms;

        // 第一层去重：同 peripheral_id 极短时间内的拆包事件
        let is_split_event = self
            .last_peripheral_ts
            .get(&pkt.peripheral_id)
            .map(|&prev| ts.saturating_sub(prev) <= SAME_PERIPHERAL_MERGE_MS)
            .unwrap_or(false);
        self.last_peripheral_ts
            .insert(pkt.peripheral_id.clone(), ts);

        let dev_id = info.device_id.clone();
        let prev_lid = self.tracks.get(&dev_id).and_then(|t| t.last_lid_open);
        let prev_lid_counter = self.tracks.get(&dev_id).and_then(|t| t.last_lid_counter);
        let prev_seen_ms = self.tracks.get(&dev_id).map(|t| t.state.last_seen_ms);
        let suppress_secondary_lid = self
            .tracks
            .get(&dev_id)
            .map(|t| !info.is_primary_battery_source && !t.allows_secondary_update(ts))
            .unwrap_or(false);
        let new_lid = if suppress_secondary_lid {
            None
        } else {
            info.lid_open
        };
        let new_lid_counter = if suppress_secondary_lid {
            None
        } else {
            info.lid_counter
        };
        let is_new_track = !self.tracks.contains_key(&dev_id);
        let absence_ms_for_log = self.effective_absence_ms();

        let was_absent = self
            .tracks
            .get(&dev_id)
            .map(|t| !t.present)
            .unwrap_or(false);

        if let Some(track) = self.tracks.get_mut(&dev_id) {
            track.merge_adv(info, ts, &self.config);
            track.present = true;
        } else {
            self.tracks.insert(
                dev_id.clone(),
                DeviceTrack::from_adv(info, ts, &self.config),
            );
        }

        let track = self.tracks.get_mut(&dev_id).unwrap();
        // 仅在广播明确携带开合盖状态时更新记忆，避免多帧协议中夹杂的 None 帧冲掉已开盖状态
        if new_lid.is_some() {
            track.last_lid_open = new_lid;
        }
        if new_lid_counter.is_some() {
            track.last_lid_counter = new_lid_counter;
        }

        if is_new_track {
            debug!(
                "新建设备轨迹 dev={} name={} caps.lid_event={} caps.wear={}",
                dev_id,
                track.state.name,
                track.state.capabilities.has_lid_event,
                track.state.capabilities.has_wear_detection
            );
        } else if was_absent {
            debug!(
                "软离场设备重新出现 dev={} name={} prev_lid={:?} new_lid={:?}",
                dev_id, track.state.name, prev_lid, new_lid
            );
        } else if let Some(prev) = prev_seen_ms {
            let gap = ts.saturating_sub(prev);
            if gap >= DEBUG_GAP_LOG_MS
                && track.state.rssi.is_some_and(|r| r >= DEBUG_PACKET_MIN_RSSI)
            {
                debug!(
                    "广播间隔 {}ms dev={} name={} phase={:?}（离场阈值 {}ms）",
                    gap, dev_id, track.state.name, track.phase, absence_ms_for_log
                );
            }
        }

        // 明确收到关盖信号：立即解锁并关闭弹窗，同时向 UI 推送合盖后的最新状态
        if new_lid == Some(false) {
            debug!(
                "收到关盖信号 dev={} phase={:?}，重置为 Idle",
                dev_id, track.phase
            );
            track.window.clear();
            if matches!(track.phase, DebouncePhase::PopupActive { .. }) {
                events.push(EngineEvent::PopupDismissed {
                    device_id: dev_id,
                    reason: DismissReason::DeviceLeft,
                });
            }
            track.phase = DebouncePhase::Idle;
            events.push(EngineEvent::DeviceUpdated {
                device: track.state.clone(),
            });
            return events;
        }

        // 第二层去重：拆包事件或同设备 20ms 内多 ID 并发包，只更新状态不加防抖样本
        let too_close_for_sample = is_split_event
            || track
                .last_sample_counted_ms
                .map(|prev| ts.saturating_sub(prev) < SAME_DEVICE_SAMPLE_GAP_MS)
                .unwrap_or(false);

        if track.state.rssi.is_some_and(|r| r >= DEBUG_PACKET_MIN_RSSI) {
            debug!(
                "收包 dev={} name={} rssi={:?} lid={:?} conn={:?} host_tail={:?} local_tail={:?} split={} dedup={} phase={:?} window={}",
                dev_id,
                track.state.name,
                track.state.rssi,
                new_lid,
                track.state.connection,
                track.state.connected_host_tail,
                self.config.local_host_mac_tail,
                is_split_event,
                too_close_for_sample,
                track.phase,
                track.window.len()
            );
        }

        if too_close_for_sample {
            events.push(EngineEvent::DeviceUpdated {
                device: track.state.clone(),
            });
            return events;
        }

        // 过滤蓝牙规范中的无效 RSSI 哨兵值（如 127），避免误触发强信号快弹
        let Some(rssi) = track.state.rssi.filter(|&r| (-120..=0).contains(&r)) else {
            debug!(
                "RSSI 无效，忽略防抖 dev={} rssi={:?}",
                dev_id, track.state.rssi
            );
            events.push(EngineEvent::DeviceUpdated {
                device: track.state.clone(),
            });
            return events;
        };

        let prox = &self.config.proximity;
        let lid_counter_changed = new_lid_counter.is_some()
            && prev_lid_counter.is_some()
            && new_lid_counter != prev_lid_counter;
        let lid_trigger_ok = if !track.state.capabilities.has_lid_event {
            true
        } else {
            // 首次开盖、Closed -> Open，或开盖计数器变更（兼容合盖静默休眠未发关盖帧的真机情况）
            new_lid == Some(true) && (prev_lid != Some(true) || lid_counter_changed)
        };

        // 如果已经在弹窗、冷却或本轮已静默锁定，只刷新状态，不重复触发
        if matches!(
            track.phase,
            DebouncePhase::PopupActive { .. }
                | DebouncePhase::Cooldown { .. }
                | DebouncePhase::Latched
        ) {
            events.push(EngineEvent::DeviceUpdated {
                device: track.state.clone(),
            });
            return events;
        }

        track.last_sample_counted_ms = Some(ts);

        // 已绑定且带明确开盖信号的耳机（例如用户自己的 AirPods）开盖直接触发，不再卡近场阈值；
        // 强信号快速通道仍沿用全局 fast_trigger_rssi_dbm
        let is_bound_lid_open = self.bound_device_ids.contains(&dev_id)
            && track.state.capabilities.has_lid_event
            && lid_trigger_ok;
        if (is_bound_lid_open || rssi >= prox.fast_trigger_rssi_dbm) && lid_trigger_ok {
            info!(
                "触发弹窗({}) dev={} name={} rssi={} 阈值={} has_lid_event={} lid={:?}",
                if is_bound_lid_open {
                    "已绑定开盖直弹"
                } else {
                    "强信号快速通道"
                },
                dev_id,
                track.state.name,
                rssi,
                prox.fast_trigger_rssi_dbm,
                track.state.capabilities.has_lid_event,
                new_lid
            );
            track.window.clear();
            track.phase = DebouncePhase::PopupActive { shown_at_ms: ts };
            events.push(EngineEvent::PopupTriggered {
                device: track.state.clone(),
            });
            return events;
        }

        if rssi >= prox.fast_trigger_rssi_dbm && !lid_trigger_ok {
            debug!(
                "强信号但开盖条件不满足，不走快速通道 dev={} rssi={} lid={:?} prev_lid={:?}",
                dev_id, rssi, new_lid, prev_lid
            );
        }

        // 普通通道
        if rssi < prox.normal_trigger_rssi_dbm {
            debug!(
                "信号弱于普通阈值，不计入防抖 dev={} rssi={} 阈值={}",
                dev_id, rssi, prox.normal_trigger_rssi_dbm
            );
        }
        if rssi >= prox.normal_trigger_rssi_dbm {
            track.phase = DebouncePhase::PendingConfirm;
            track.window.push_back((ts, rssi));
            let cutoff = ts.saturating_sub(prox.confirm_window_max_ms as u64);
            while let Some(&(t, _)) = track.window.front() {
                if t < cutoff {
                    track.window.pop_front();
                } else {
                    break;
                }
            }
            let min_pkts = prox.confirm_window_packets.max(1) as usize;
            if track.window.len() >= min_pkts {
                let sum: i32 = track.window.iter().map(|&(_, r)| r as i32).sum();
                let avg = sum / (track.window.len() as i32);
                let lid_ready = !track.state.capabilities.has_lid_event || new_lid == Some(true);
                debug!(
                    "普通通道确认窗口 dev={} 包数={}/{} 平均={}dBm 阈值={} lid_ready={}",
                    dev_id,
                    track.window.len(),
                    min_pkts,
                    avg,
                    prox.normal_trigger_rssi_dbm,
                    lid_ready
                );
                if avg >= prox.normal_trigger_rssi_dbm as i32 && lid_ready {
                    info!(
                        "触发弹窗(普通通道) dev={} name={} 平均rssi={} 包数={} has_lid_event={} lid={:?}",
                        dev_id,
                        track.state.name,
                        avg,
                        track.window.len(),
                        track.state.capabilities.has_lid_event,
                        new_lid
                    );
                    track.window.clear();
                    track.phase = DebouncePhase::PopupActive { shown_at_ms: ts };
                    events.push(EngineEvent::PopupTriggered {
                        device: track.state.clone(),
                    });
                    return events;
                }
            }
        }

        events.push(EngineEvent::DeviceUpdated {
            device: track.state.clone(),
        });
        events
    }

    pub fn tick(&mut self, now_ms: u64) -> Vec<EngineEvent> {
        let mut events = Vec::new();
        let absence_ms = self.effective_absence_ms();
        let prox = &self.config.proximity;
        let dismiss_ms = (prox.popup_auto_dismiss_secs as u64) * 1000;
        let cooldown_ms = (prox.cooldown_secs as u64) * 1000;

        for (dev_id, track) in self.tracks.iter_mut() {
            // 先检查弹窗自动消失
            if let DebouncePhase::PopupActive { shown_at_ms } = track.phase {
                if now_ms.saturating_sub(shown_at_ms) >= dismiss_ms {
                    info!(
                        "弹窗超时收起 dev={} name={} 已显示={}ms，进入冷却 {}s",
                        dev_id,
                        track.state.name,
                        now_ms.saturating_sub(shown_at_ms),
                        prox.cooldown_secs
                    );
                    track.phase = DebouncePhase::Cooldown {
                        started_at_ms: now_ms,
                    };
                    events.push(EngineEvent::PopupDismissed {
                        device_id: dev_id.clone(),
                        reason: DismissReason::Timeout,
                    });
                }
            }

            // 软离场超时：不再限于非 Idle，确保从未触发弹窗的远场设备也会按时离场
            if track.present && now_ms.saturating_sub(track.state.last_seen_ms) >= absence_ms {
                // 离场判定是"同一次在场却再次弹窗"的关键，info 级别就要能看到间隔
                info!(
                    "判定软离场，重置为 Idle dev={} name={} 静默={}ms（生效阈值 {}ms，配置值 {}s，协议下限 {}ms）原状态={:?} 最后rssi={:?}",
                    dev_id,
                    track.state.name,
                    now_ms.saturating_sub(track.state.last_seen_ms),
                    absence_ms,
                    prox.absence_reset_secs,
                    PROTOCOL_MIN_ABSENCE_MS,
                    track.phase,
                    track.state.rssi
                );
                if matches!(track.phase, DebouncePhase::PopupActive { .. }) {
                    events.push(EngineEvent::PopupDismissed {
                        device_id: dev_id.clone(),
                        reason: DismissReason::DeviceLeft,
                    });
                }
                track.present = false;
                track.phase = DebouncePhase::Idle;
                track.window.clear();
                // 清空瞬态实时字段，保留 classic_mac 与 last_lid_open 供短时重现复用
                track.state.lid_open = None;
                track.state.wear = None;
                track.state.rssi = None;
                track.state.battery = BatteryInfo::default();
                track.state.noise_control = None;
                track.state.connection = ConnectionState::Disconnected;
                track.missing_bat_ticks = [0; 4];
                track.last_primary_battery_ms = None;
                events.push(EngineEvent::DeviceLost {
                    device_id: dev_id.clone(),
                });
                continue;
            }

            // 最后检查冷却结束：转入 Latched，静置持续广播不再反复弹窗，等离场或关盖才回 Idle
            if let DebouncePhase::Cooldown { started_at_ms } = track.phase {
                if now_ms.saturating_sub(started_at_ms) >= cooldown_ms {
                    debug!(
                        "冷却结束，转入静默锁定 dev={} name={}（等离场或关盖才会再弹）",
                        dev_id, track.state.name
                    );
                    track.phase = DebouncePhase::Latched;
                }
            }
        }

        // 延迟硬回收：长期未再出现的设备彻底移出内存，并同步清理外设去重表
        let evict_ms = TRACK_HARD_EVICT_MS.max(absence_ms);
        self.tracks.retain(|dev_id, track| {
            let keep = track.present || now_ms.saturating_sub(track.state.last_seen_ms) < evict_ms;
            if !keep {
                debug!(
                    "硬回收长期离场设备轨迹 dev={} name={} 静默={}ms",
                    dev_id,
                    track.state.name,
                    now_ms.saturating_sub(track.state.last_seen_ms)
                );
            }
            keep
        });
        self.last_peripheral_ts
            .retain(|_, last_ts| now_ms.saturating_sub(*last_ts) < evict_ms);

        events
    }

    pub fn dismiss_popup(
        &mut self,
        device_id: &str,
        reason: DismissReason,
        now_ms: u64,
    ) -> Vec<EngineEvent> {
        let Some(track) = self.tracks.get_mut(device_id) else {
            debug!("关闭弹窗被忽略：找不到设备 dev={}", device_id);
            return vec![];
        };
        if matches!(track.phase, DebouncePhase::PopupActive { .. }) {
            info!(
                "弹窗被关闭 dev={} name={} reason={:?}，进入冷却",
                device_id, track.state.name, reason
            );
            track.phase = DebouncePhase::Cooldown {
                started_at_ms: now_ms,
            };
            vec![EngineEvent::PopupDismissed {
                device_id: device_id.to_string(),
                reason,
            }]
        } else {
            debug!(
                "关闭弹窗被忽略：当前不在弹窗状态 dev={} phase={:?} reason={:?}",
                device_id, track.phase, reason
            );
            vec![]
        }
    }

    /// 把控制通道（如 RFCOMM 0x0E/0xF4）上报的状态补丁写回设备状态
    pub fn apply_state_patch(
        &mut self,
        device_id_or_mac: &str,
        patch: StatePatch,
    ) -> Option<EngineEvent> {
        let want_mac = normalize_mac(device_id_or_mac);
        let Some(track) = self.tracks.values_mut().find(|t| {
            t.present
                && (t.state.id == device_id_or_mac
                    || t.state
                        .classic_mac
                        .as_deref()
                        .map(|m| normalize_mac(m) == want_mac)
                        .unwrap_or(false))
        }) else {
            debug!(
                "状态补丁没找到对应设备 key={} patch={:?}",
                device_id_or_mac, patch
            );
            return None;
        };
        debug!(
            "应用控制通道状态补丁 dev={} name={} patch={:?}",
            track.state.id, track.state.name, patch
        );

        if let Some(bat) = patch.battery {
            track.merge_battery_smoothed(bat);
            // 控制通道上报的电量为准，同步刷新主源时间戳防止被副广播源旧缓存刷回
            track.last_primary_battery_ms = Some(track.state.last_seen_ms);
        }
        if let Some(nc) = patch.noise_control {
            track.state.noise_control = Some(nc);
        }
        if let Some(w) = patch.wear {
            track.state.wear = Some(w);
        }
        if let Some(t) = patch.toggles {
            track.state.toggles = t;
        }
        Some(EngineEvent::DeviceUpdated {
            device: track.state.clone(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader};
    use std::path::PathBuf;

    fn beats_pkt(ts: u64, pid: &str, rssi: i16, hex_mfr: &str) -> RawBlePacket {
        RawBlePacket {
            timestamp_ms: ts,
            event_kind: "manufacturer_data".into(),
            peripheral_id: pid.into(),
            local_name: Some("LE-Beats".into()),
            rssi: Some(rssi),
            tx_power: None,
            manufacturer_data: [(0x004C, hex_mfr.to_string())].into_iter().collect(),
            service_data: Default::default(),
            services: vec![],
        }
    }

    fn redmi_pkt(ts: u64, pid: &str, rssi: i16) -> RawBlePacket {
        RawBlePacket {
            timestamp_ms: ts,
            event_kind: "service_data".into(),
            peripheral_id: pid.into(),
            local_name: None,
            rssi: Some(rssi),
            tx_power: None,
            manufacturer_data: Default::default(),
            service_data: [(
                "0000fd2d-0000-1000-8000-00805f9b34fb".into(),
                "01010600b105d4adf2057400d0da64066c5017277f800100".into(),
            )]
            .into_iter()
            .collect(),
            services: vec![],
        }
    }

    const BEATS_UNCONN: &str = "071901172000088081070000570f0f08000000000000007a50eb70";
    const BEATS_CONN_MAC: &str = "071901172000088007070404550f0faabbcc0000000000905cdbb2";

    #[test]
    fn 无效_rssi_127_不误弹窗() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());
        let ev = eng.handle_packet(&beats_pkt(1000, "p1", 127, BEATS_UNCONN));
        assert!(!ev
            .iter()
            .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));
    }

    #[test]
    fn 小米副源不覆盖主源充电状态_防止闪烁() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());
        // 主源（带 0x038F）：左 90% 充电中 (da)，在盒开盖 (b[4]=0xbb)
        let mut primary = redmi_pkt(1000, "bbb8", -60);
        primary.manufacturer_data.insert(
            0x038F,
            "1601164d4edad064ccbbaa00000264817cfa000002665544".into(),
        );
        primary.service_data.insert(
            "0000fd2d-0000-1000-8000-00805f9b34fb".into(),
            "01010600bb07a1b2c3d4e5f6d0da64066c5017277f800100".into(),
        );
        eng.handle_packet(&primary);
        assert!(eng.devices()[0].battery.charging_left);
        assert_eq!(eng.devices()[0].lid_open, Some(true));

        // 500ms 后副源（不带 0x038F，带旧缓存 5a=未充电、b[4]=0x90=合盖）到达，不能把充电与开盖翻回去
        let mut secondary = redmi_pkt(1500, "fe31", -60);
        secondary.service_data.insert(
            "0000fd2d-0000-1000-8000-00805f9b34fb".into(),
            "010106009005a1b2c3d4e5f6d05a64066c5017277f800100".into(),
        );
        eng.handle_packet(&secondary);
        assert!(eng.devices()[0].battery.charging_left);
        assert_eq!(eng.devices()[0].lid_open, Some(true));
    }

    #[test]
    fn apply_state_patch_按_mac_更新降噪和电量() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());
        let mut p = redmi_pkt(1000, "fe31", -60);
        p.manufacturer_data.insert(0xFF00, "00665544000002".into());
        eng.handle_packet(&p);

        let ev = eng
            .apply_state_patch(
                "02-00-00-44-55-66",
                StatePatch {
                    noise_control: Some(crate::model::NoiseControlState {
                        mode: crate::model::AncMode::Transparency,
                        level: None,
                        active_toggles: vec![],
                    }),
                    ..Default::default()
                },
            )
            .unwrap();
        match ev {
            EngineEvent::DeviceUpdated { device } => {
                assert_eq!(
                    device.noise_control.unwrap().mode,
                    crate::model::AncMode::Transparency
                );
            }
            _ => panic!(),
        }
    }

    #[test]
    fn 弱信号不弹窗() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());
        for i in 0..5 {
            let ev = eng.handle_packet(&beats_pkt(1000 + i * 300, "p1", -70, BEATS_UNCONN));
            assert!(!ev
                .iter()
                .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));
        }
    }

    #[test]
    fn 强信号_1_包快弹_且冷却期内不重复弹() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());
        let ev = eng.handle_packet(&beats_pkt(1000, "p1", -44, BEATS_UNCONN));
        assert!(matches!(ev[0], EngineEvent::PopupTriggered { .. }));

        // 6 秒自动消失 -> 进入 25 秒冷却
        let d = eng.tick(7000);
        assert!(matches!(
            d[0],
            EngineEvent::PopupDismissed {
                reason: DismissReason::Timeout,
                ..
            }
        ));

        // 冷却期内再来强信号，不弹
        let ev2 = eng.handle_packet(&beats_pkt(12000, "p1", -42, BEATS_UNCONN));
        assert!(!ev2
            .iter()
            .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));

        // 连续 15 秒（协议下限）收不到广播（12000 + 15000 = 27000）离场解锁
        eng.tick(27500);
        let ev3 = eng.handle_packet(&beats_pkt(28000, "p1", -44, BEATS_UNCONN));
        assert!(matches!(ev3[0], EngineEvent::PopupTriggered { .. }));
    }

    #[test]
    fn 普通信号_同毫秒拆包不重复计数_满_3_包才弹() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());
        // 同一广播拆成 3 条 <= 10ms 事件，只能算 1 包，不能直接弹
        for dt in [0, 2, 4] {
            let ev = eng.handle_packet(&beats_pkt(1000 + dt, "p1", -52, BEATS_UNCONN));
            assert!(!ev
                .iter()
                .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));
        }
        // 第 2 包
        let ev = eng.handle_packet(&beats_pkt(1500, "p1", -52, BEATS_UNCONN));
        assert!(!ev
            .iter()
            .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));
        // 第 3 包（在 2500ms 窗口内）-> 弹窗
        let ev = eng.handle_packet(&beats_pkt(2000, "p1", -52, BEATS_UNCONN));
        assert!(matches!(ev[0], EngineEvent::PopupTriggered { .. }));
    }

    #[test]
    fn redmi_三个_id_聚合成一台设备() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());
        // 同时收到 3 个 ID，间隔 < 20ms，应该算作 1 个逻辑设备、1 次样本，不直接弹
        assert!(!eng
            .handle_packet(&redmi_pkt(1000, "id1", -52))
            .iter()
            .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));
        assert!(!eng
            .handle_packet(&redmi_pkt(1005, "id2", -52))
            .iter()
            .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));
        assert!(!eng
            .handle_packet(&redmi_pkt(1010, "id3", -52))
            .iter()
            .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));
        assert_eq!(eng.devices().len(), 1);
    }

    #[test]
    fn 已连本机仍可弹出电量卡片并标记为已连接() {
        let cfg = AppConfig {
            local_host_mac_tail: Some([0xaa, 0xbb, 0xcc]),
            ..Default::default()
        };
        let mut eng = ProximityEngine::with_builtins(cfg);
        let ev = eng.handle_packet(&beats_pkt(1000, "p1", -42, BEATS_CONN_MAC));
        assert!(matches!(ev[0], EngineEvent::PopupTriggered { .. }));
        assert_eq!(eng.devices()[0].connection, ConnectionState::Connected);
    }

    fn load_fixture(name: &str) -> Vec<RawBlePacket> {
        let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures")
            .join(name);
        let f = std::fs::File::open(path).unwrap();
        BufReader::new(f)
            .lines()
            .map_while(Result::ok)
            .filter_map(|l| serde_json::from_str::<RawBlePacket>(&l).ok())
            .collect()
    }

    #[test]
    fn 真机样本_beats2_和_redmi2_集成校验() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());
        for p in load_fixture("beats-studio-pro-2.jsonl") {
            eng.tick(p.timestamp_ms);
            eng.handle_packet(&p);
        }
        let beats: Vec<_> = eng
            .devices()
            .into_iter()
            .filter(|d| d.model_id.as_deref() == Some("0x1720"))
            .collect();
        assert_eq!(beats.len(), 1);
        assert_eq!(beats[0].battery.single, Some(85));
        assert_eq!(beats[0].connected_host_tail, Some([0xaa, 0xbb, 0xcc]));

        let mut eng2 = ProximityEngine::with_builtins(AppConfig::default());
        for p in load_fixture("redmi-buds-5-pro-2.jsonl") {
            eng2.tick(p.timestamp_ms);
            eng2.handle_packet(&p);
        }
        let redmi: Vec<_> = eng2
            .devices()
            .into_iter()
            .filter(|d| d.name == "Redmi Buds 5 Pro")
            .collect();
        assert_eq!(redmi.len(), 1);
        assert_eq!(redmi[0].classic_mac.as_deref(), Some("02:00:00:44:55:66"));
        assert_eq!(redmi[0].connected_host_tail, Some([0xaa, 0xbb, 0xcc]));
    }

    #[test]
    fn 静置持续广播_冷却结束后不再反复弹窗() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());
        let ev1 = eng.handle_packet(&beats_pkt(1000, "p1", -44, BEATS_UNCONN));
        assert!(matches!(ev1[0], EngineEvent::PopupTriggered { .. }));

        // 持续每 2 秒发强信号广播，跨越 6s 自动消失和 25s 冷却期一直到 40s，全程不应再触发第二次弹窗
        let mut ts = 3000;
        while ts <= 40_000 {
            eng.tick(ts);
            let ev = eng.handle_packet(&beats_pkt(ts, "p1", -44, BEATS_UNCONN));
            assert!(
                !ev.iter()
                    .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })),
                "ts={ts} 不应反复弹窗"
            );
            ts += 2000;
        }
    }

    #[test]
    fn 静置锁定后_离场超时再回来可重新弹窗() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());
        assert!(matches!(
            eng.handle_packet(&beats_pkt(1000, "p1", -44, BEATS_UNCONN))[0],
            EngineEvent::PopupTriggered { .. }
        ));
        // 持续每 2 秒广播到 35s，确保走过 6s 弹窗 + 25s 冷却进入 Latched
        let mut ts = 3000;
        while ts <= 35_000 {
            eng.tick(ts);
            let ev = eng.handle_packet(&beats_pkt(ts, "p1", -44, BEATS_UNCONN));
            assert!(!ev
                .iter()
                .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));
            ts += 2000;
        }

        // 停播超过 15s（35s -> 51s）离场解锁 -> 再回来应重新弹窗
        eng.tick(51_000);
        let ev_back = eng.handle_packet(&beats_pkt(52_000, "p1", -44, BEATS_UNCONN));
        assert!(matches!(ev_back[0], EngineEvent::PopupTriggered { .. }));
    }

    /// 回归：戴着耳机时广播偶尔稀疏（真机最大间隔 10.2s），不能被当成离场再重复弹窗。
    /// 对应日志里 16:24:22、16:29:42 等多次误弹，间隔 7.2s~10.2s。
    #[test]
    fn 广播稀疏到_10_秒不算离场_不重复弹窗() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());
        assert!(matches!(
            eng.handle_packet(&beats_pkt(1000, "p1", -44, BEATS_UNCONN))[0],
            EngineEvent::PopupTriggered { .. }
        ));
        // 走过 6s 弹窗 + 25s 冷却进入 Latched
        let mut ts = 3000;
        while ts <= 35_000 {
            eng.tick(ts);
            eng.handle_packet(&beats_pkt(ts, "p1", -44, BEATS_UNCONN));
            ts += 2000;
        }
        // 之后每隔 7~10 秒才来一个包（模拟真机最稀疏的情况），共持续 2 分钟，都不该再弹
        let gaps = [7200u64, 10_200, 8700, 7800, 10_200, 9000, 7200, 10_000];
        let mut ts = 35_000;
        for gap in gaps {
            // 间隔内每 500ms 一次 tick，与运行时的定时器一致
            let mut t = ts + 500;
            while t < ts + gap {
                let ev = eng.tick(t);
                assert!(
                    !ev.iter()
                        .any(|e| matches!(e, EngineEvent::PopupDismissed { .. })),
                    "间隔 {gap}ms 内不应判定离场（t={t}）"
                );
                t += 500;
            }
            ts += gap;
            eng.tick(ts);
            let ev = eng.handle_packet(&beats_pkt(ts, "p1", -44, BEATS_UNCONN));
            assert!(
                !ev.iter()
                    .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })),
                "间隔 {gap}ms 后不应重复弹窗（ts={ts}）"
            );
        }
    }

    /// 配置文件里旧的 7 秒不能绕过协议下限
    #[test]
    fn 配置值低于协议下限时按下限算() {
        let mut cfg = AppConfig::default();
        cfg.proximity.absence_reset_secs = 7;
        let eng = ProximityEngine::with_builtins(cfg);
        assert_eq!(eng.effective_absence_ms(), PROTOCOL_MIN_ABSENCE_MS);

        let mut cfg = AppConfig::default();
        cfg.proximity.absence_reset_secs = 30;
        let eng = ProximityEngine::with_builtins(cfg);
        assert_eq!(eng.effective_absence_ms(), 30_000);
    }

    #[test]
    fn 单帧电量瞬时离线毛刺不闪烁_连续离线才清空() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());
        let mut pkt = redmi_pkt(1000, "bbb8", -60);
        // 0x038F 主源：左 100(64)、右 100(64)、盒 95(5f)
        pkt.manufacturer_data.insert(
            0x038F,
            "1601164d4e64645fccbbaa00000264817cfa000002665544".into(),
        );
        eng.handle_packet(&pkt);
        assert_eq!(eng.devices()[0].battery.right, Some(100));

        // 连续 2 包右耳变成 0xff (None)，仍保留 100 防闪烁
        for dt in [500, 1000] {
            let mut glitch = redmi_pkt(1000 + dt, "bbb8", -60);
            glitch.manufacturer_data.insert(
                0x038F,
                "1601164d4e64ff5fccbbaa00000264817cfa000002665544".into(),
            );
            eng.handle_packet(&glitch);
            assert_eq!(eng.devices()[0].battery.right, Some(100));
        }

        // 第 3 包仍为 0xff (None)，确认真的离线才清空
        let mut off3 = redmi_pkt(2500, "bbb8", -60);
        off3.manufacturer_data.insert(
            0x038F,
            "1601164d4e64ff5fccbbaa00000264817cfa000002665544".into(),
        );
        eng.handle_packet(&off3);
        assert_eq!(eng.devices()[0].battery.right, None);

        // 随后右耳恢复 99(63)
        let mut back = redmi_pkt(3000, "bbb8", -60);
        back.manufacturer_data.insert(
            0x038F,
            "1601164d4e64635fccbbaa00000264817cfa000002665544".into(),
        );
        eng.handle_packet(&back);
        assert_eq!(eng.devices()[0].battery.right, Some(99));
    }

    #[test]
    fn 远场_idle_设备超时也会软离场且不重复推送() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());
        // 弱信号设备停留在 Idle 阶段
        eng.handle_packet(&beats_pkt(1000, "far1", -78, BEATS_UNCONN));
        assert_eq!(eng.devices().len(), 1);
        let dev_id = eng.devices()[0].id.clone();

        // 15 秒后软离场：推 DeviceLost，devices() 不再包含它
        let ev1 = eng.tick(16_000);
        assert!(ev1
            .iter()
            .any(|e| matches!(e, EngineEvent::DeviceLost { device_id } if device_id == &dev_id)));
        assert!(eng.devices().is_empty());

        // 后续 tick 不重复推 DeviceLost
        let ev2 = eng.tick(20_000);
        assert!(ev2.is_empty());
    }

    #[test]
    fn 软离场清空佩戴与电量且_5_分钟后硬回收() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());
        eng.handle_packet(&beats_pkt(1000, "p1", -65, BEATS_UNCONN));
        let dev_id = eng.devices()[0].id.clone();

        // 通过控制通道写入佩戴状态（模拟 AppleNativeControlBridge 回写）
        let patch_ev = eng.apply_state_patch(
            &dev_id,
            StatePatch {
                wear: Some(crate::model::WearState {
                    left_in_ear: Some(true),
                    right_in_ear: Some(true),
                }),
                ..Default::default()
            },
        );
        assert!(patch_ev.is_some());
        assert!(eng.devices()[0].wear.is_some());

        // 15s 后软离场：推 DeviceLost、清空瞬态字段、且迟到补丁不再命中
        let lost = eng.tick(16_000);
        assert!(lost
            .iter()
            .any(|e| matches!(e, EngineEvent::DeviceLost { device_id } if device_id == &dev_id)));
        assert!(eng.devices().is_empty());
        assert!(eng.tracks.contains_key(&dev_id));
        assert!(eng
            .apply_state_patch(
                &dev_id,
                StatePatch {
                    wear: Some(crate::model::WearState {
                        left_in_ear: Some(true),
                        right_in_ear: Some(true),
                    }),
                    ..Default::default()
                },
            )
            .is_none());

        // 短时重现后不会带出关机前残留的 wear
        eng.handle_packet(&beats_pkt(20_000, "p1", -65, BEATS_UNCONN));
        assert_eq!(eng.devices().len(), 1);
        assert!(eng.devices()[0].wear.is_none());

        // 再次静默超过 5 分钟 -> 彻底硬回收 track 和 last_peripheral_ts
        eng.tick(35_000);
        assert!(eng.tracks.contains_key(&dev_id));
        eng.tick(20_000 + TRACK_HARD_EVICT_MS);
        assert!(!eng.tracks.contains_key(&dev_id));
        assert!(!eng.last_peripheral_ts.contains_key("p1"));
    }

    struct MockLidDriver;
    impl crate::driver::AdvertisementParser for MockLidDriver {
        fn matches(&self, adv: &RawBlePacket) -> bool {
            adv.manufacturer_data.contains_key(&0xBEEF)
        }
        fn parse(&self, adv: &RawBlePacket) -> Option<AdvertisementInfo> {
            let lid_open = match adv.manufacturer_data.get(&0xBEEF)?.as_str() {
                "01" => Some(true),
                "00" => Some(false),
                _ => None,
            };
            Some(AdvertisementInfo {
                device_id: format!("mock:lid:{}", adv.peripheral_id),
                brand: "mock".into(),
                name: "Mock Lid Buds".into(),
                has_explicit_name: false,
                model_id: None,
                lid_open,
                lid_counter: None,
                battery: BatteryInfo {
                    left: Some(80),
                    ..Default::default()
                },
                wear: None,
                capabilities: crate::model::DeviceCapabilities {
                    form_factor: crate::model::FormFactor::TwsWithCase,
                    has_lid_event: true,
                    has_wear_detection: false,
                    noise_control: None,
                    toggles: vec![],
                    control_transport: crate::model::TransportKind::None,
                },
                classic_mac: None,
                connected_host_tail: None,
                rssi: adv.rssi,
                is_primary_battery_source: true,
            })
        }
    }

    fn mock_lid_pkt(ts: u64, open: Option<bool>, rssi: i16) -> RawBlePacket {
        let hex_val = match open {
            Some(true) => "01",
            Some(false) => "00",
            None => "ff",
        };
        RawBlePacket {
            timestamp_ms: ts,
            event_kind: "manufacturer_data".into(),
            peripheral_id: "lid1".into(),
            local_name: None,
            rssi: Some(rssi),
            tx_power: None,
            manufacturer_data: [(0xBEEF, hex_val.into())].into_iter().collect(),
            service_data: Default::default(),
            services: vec![],
        }
    }

    #[test]
    fn 关盖推送状态更新_且开盖设备软离场或夹空帧不误弹窗() {
        let mut reg = DriverRegistry::empty();
        reg.register(Box::new(MockLidDriver));
        let mut eng = ProximityEngine::new(AppConfig::default(), reg);

        // 首次开盖 -> 触发弹窗
        let ev1 = eng.handle_packet(&mock_lid_pkt(1000, Some(true), -42));
        assert!(ev1
            .iter()
            .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));

        // 15 秒软离场，但保留 last_lid_open = Some(true)
        let ev_lost = eng.tick(16_000);
        assert!(ev_lost
            .iter()
            .any(|e| matches!(e, EngineEvent::DeviceLost { .. })));

        // 18 秒先来一帧不含开盖字段的广播（None），不应冲掉 last_lid_open 记忆
        let ev_none = eng.handle_packet(&mock_lid_pkt(18_000, None, -42));
        assert!(!ev_none
            .iter()
            .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));

        // 20 秒再来开盖帧：因上次已知状态仍是开盖，UI 恢复显示但不应误触发第二次弹窗
        let ev_back = eng.handle_packet(&mock_lid_pkt(20_000, Some(true), -42));
        assert!(!ev_back
            .iter()
            .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));
        assert!(ev_back
            .iter()
            .any(|e| matches!(e, EngineEvent::DeviceUpdated { .. })));

        // 明确合盖：必须推送 DeviceUpdated（修复 G4），且之后再开盖能重新弹窗
        let ev_close = eng.handle_packet(&mock_lid_pkt(21_000, Some(false), -42));
        assert!(ev_close.iter().any(
            |e| matches!(e, EngineEvent::DeviceUpdated { device } if device.lid_open == Some(false))
        ));

        let ev_reopen = eng.handle_packet(&mock_lid_pkt(22_000, Some(true), -42));
        assert!(ev_reopen
            .iter()
            .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));
    }

    fn airpods2_real_pkt(ts: u64, uuid: &str, rssi: i16, lid_hex: &str) -> RawBlePacket {
        RawBlePacket {
            timestamp_ms: ts,
            event_kind: "manufacturer_data".into(),
            peripheral_id: uuid.into(),
            local_name: Some("My AirPods 🎧".into()),
            rssi: Some(rssi),
            tx_power: None,
            manufacturer_data: [(
                0x004C,
                format!("0719010f2074aab7{lid_hex}000000000000000000000000000000000000"),
            )]
            .into_iter()
            .collect(),
            service_data: Default::default(),
            services: vec![],
        }
    }

    #[test]
    fn 已绑定_airpods_开盖不卡近场阈值直接弹窗_且合盖收起后再开盖可重弹() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());
        eng.set_bound_device_ids(["apple:0f20:own".to_string()]);

        // 桌边实测 RSSI=-66 dBm 开盖包 -> 已绑定直接弹窗
        let ev1 = eng.handle_packet(&airpods2_real_pkt(1000, "own", -66, "01"));
        assert!(ev1
            .iter()
            .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));

        // 同轮开盖持续广播不再反复弹
        let ev2 = eng.handle_packet(&airpods2_real_pkt(1500, "own", -64, "01"));
        assert!(!ev2
            .iter()
            .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));

        // 合盖信号（bit3=1, 0x09）立即收起弹窗
        let ev_close = eng.handle_packet(&airpods2_real_pkt(2000, "own", -65, "09"));
        assert!(ev_close.iter().any(|e| matches!(
            e,
            EngineEvent::PopupDismissed {
                reason: DismissReason::DeviceLeft,
                ..
            }
        )));

        // 合盖后再开盖，重新触发弹窗
        let ev_reopen = eng.handle_packet(&airpods2_real_pkt(3000, "own", -66, "02"));
        assert!(ev_reopen
            .iter()
            .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));

        // 模拟合盖静默休眠未发关盖帧、15 秒后软离场，再次开盖时计数器递增（02 -> 03）仍可重新弹窗
        let ev_lost = eng.tick(20_000);
        assert!(ev_lost
            .iter()
            .any(|e| matches!(e, EngineEvent::DeviceLost { .. })));
        let ev_reopen_after_sleep = eng.handle_packet(&airpods2_real_pkt(21_000, "own", -66, "03"));
        assert!(ev_reopen_after_sleep
            .iter()
            .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));
    }

    #[test]
    fn 未绑定_airpods_弱信号开盖与戴耳离盒均不触发弹窗() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());

        // 未绑定在 -66 dBm 开盖不触发
        let ev_unbound = eng.handle_packet(&airpods2_real_pkt(1000, "stranger", -66, "01"));
        assert!(!ev_unbound
            .iter()
            .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));

        // 已绑定但收到双耳戴在耳上（不在盒，case=0xF）的广播，即便极近也不应误弹
        eng.set_bound_device_ids(["apple:0f20:own".to_string()]);
        let in_ear_pkt = RawBlePacket {
            timestamp_ms: 2000,
            event_kind: "manufacturer_data".into(),
            peripheral_id: "own".into(),
            local_name: Some("My AirPods 🎧".into()),
            rssi: Some(-42),
            tx_power: None,
            manufacturer_data: [(
                0x004C,
                "0719010f2001888f01000000000000000000000000000000000000".into(),
            )]
            .into_iter()
            .collect(),
            service_data: Default::default(),
            services: vec![],
        };
        let ev_in_ear = eng.handle_packet(&in_ear_pkt);
        assert!(!ev_in_ear
            .iter()
            .any(|e| matches!(e, EngineEvent::PopupTriggered { .. })));
    }

    #[test]
    fn 显式广播名不会被后续无名包覆盖回型号兜底名() {
        let mut eng = ProximityEngine::with_builtins(AppConfig::default());

        // 1. 先收到带系统设备名 local_name 的开盖包
        let _ = eng.handle_packet(&airpods2_real_pkt(1000, "own", -60, "01"));
        assert_eq!(eng.devices()[0].name, "My AirPods 🎧");

        // 2. 后续收到不含 local_name 的同设备广播，名称仍保持 My AirPods 🎧，不能退回 "AirPods 2"
        let mut unnamed_pkt = airpods2_real_pkt(1500, "own", -61, "01");
        unnamed_pkt.local_name = None;
        let _ = eng.handle_packet(&unnamed_pkt);
        assert_eq!(eng.devices()[0].name, "My AirPods 🎧");

        // 3. 收到新的显式 local_name 时允许正常更新
        let mut renamed_pkt = airpods2_real_pkt(2000, "own", -61, "01");
        renamed_pkt.local_name = Some("NewPods".into());
        let _ = eng.handle_packet(&renamed_pkt);
        assert_eq!(eng.devices()[0].name, "NewPods");
    }
}
