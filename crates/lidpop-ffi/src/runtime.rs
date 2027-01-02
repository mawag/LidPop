//! FFI 入口运行时：驱动扫描任务、状态机、设备绑定与经典蓝牙控制会话。

use crate::hal_bridge::{FfiEventListener, FfiHalAdapter, FfiPlatformHal};
use crate::types::{
    FfiAncMode, FfiAppConfig, FfiBatteryDeviceSummary, FfiBatteryExportFormat, FfiBatteryReport,
    FfiBatteryReportWithLive, FfiBatterySampleInput, FfiBatteryTimeRange, FfiDeviceBinding,
    FfiDismissReason, FfiEngineEvent, FfiError, FfiHeadphoneState, FfiLiveBatteryEstimate,
    FfiLiveBatteryInput, FfiPairedDevice, FfiSampleEventKind, FfiSessionTimelineSlice,
    FfiStatePatch,
};
use lidpop_core::battery::BatteryStore;
use lidpop_core::ble::BleScanner;
use lidpop_core::config::{default_data_dir, AppConfig};
use lidpop_core::driver::xiaomi_mma::{
    is_non_generic_dialect, is_standard_rcsp_device, parse_xiaomi_device_id, XIAOAI_SERVICE_UUID,
};
use lidpop_core::driver::{
    ControlSession, DeviceCommand, DriverOutput, DriverRegistry, StatePatch,
};
use lidpop_core::engine::ProximityEngine;
use lidpop_core::hal::{ChannelCallback, ClassicChannel, HalError, PairedDeviceInfo, PlatformHal};
use lidpop_core::model::{DismissReason, HeadphoneState, TransportKind};
use lidpop_core::store::{normalize_mac, BindingResolution, BindingStore, DeviceBinding};
use log::{debug, error, info};
use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::task::JoinHandle;

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// 单台设备的经典蓝牙控制会话状态
struct ActiveControlSession {
    session: Box<dyn ControlSession>,
    channel: Option<Box<dyn ClassicChannel>>,
    ready: bool,
    pending_cmds: VecDeque<DeviceCommand>,
}

struct SessionCallback {
    mac_key: String,
    sessions: Arc<Mutex<HashMap<String, Arc<Mutex<ActiveControlSession>>>>>,
    engine: Arc<Mutex<ProximityEngine>>,
    store: Arc<Mutex<BindingStore>>,
    hal: Arc<dyn PlatformHal>,
    listener: Arc<dyn FfiEventListener>,
}

/// 统一应用状态补丁并通知 UI：先按候选 key/MAC 匹配活跃 BLE 轨迹，
/// 未命中时再按 BindingStore（含设备名称自动解析）匹配并回写；注意全程不在持锁期间调用 HAL 或 listener。
#[allow(clippy::too_many_arguments)]
fn apply_patch_and_notify(
    engine: &Arc<Mutex<ProximityEngine>>,
    store: &Arc<Mutex<BindingStore>>,
    hal: &Arc<dyn PlatformHal>,
    listener: &Arc<dyn FfiEventListener>,
    address: &str,
    matched_id: Option<&str>,
    paired_hint: Option<&[PairedDeviceInfo]>,
    patch: StatePatch,
    emit_control_event: bool,
) {
    let norm_mac = normalize_mac(address);
    let mut keys: Vec<String> = Vec::new();
    if let Some(id) = matched_id {
        keys.push(id.to_string());
    }
    if !keys.iter().any(|k| k == &norm_mac) {
        keys.push(norm_mac.clone());
    }
    {
        let st = store.lock().unwrap();
        for b in st.list() {
            if normalize_mac(&b.paired_address) == norm_mac && !keys.contains(&b.device_id) {
                keys.push(b.device_id);
            }
        }
    }
    debug!("应用状态补丁 addr={address} 候选 key={keys:?}");

    let (mut updated_event, present_devices) = {
        let mut eng = engine.lock().unwrap();
        let mut hit = None;
        for key in &keys {
            if let Some(ev) = eng.apply_state_patch(key, patch.clone()) {
                hit = Some(ev);
                break;
            }
        }
        let devices = if hit.is_none() {
            Some(eng.devices())
        } else {
            None
        };
        (hit, devices)
    };

    if updated_event.is_none() {
        if let Some(devices) = present_devices.filter(|d| !d.is_empty()) {
            let owned_paired = if paired_hint.is_some() {
                None
            } else {
                hal.list_paired_devices().ok()
            };
            if let Some(paired) = paired_hint.or(owned_paired.as_deref()) {
                let resolved_id = {
                    let st = store.lock().unwrap();
                    // Apple 广播不含 MAC，只通过精确 keys（matched_id 或 bindings 手动绑定）回写，
                    // 绝不靠名字猜附近未绑定的 Apple 轨迹（避免在办公室把本机状态写入别人同型号耳机）
                    let cands: Vec<String> = devices
                        .into_iter()
                        .filter(|dev| dev.brand != "apple")
                        .filter_map(|dev| match st.resolve(&dev, paired) {
                            BindingResolution::Matched(p)
                                if normalize_mac(&p.address) == norm_mac =>
                            {
                                Some(dev.id)
                            }
                            _ => None,
                        })
                        .collect();
                    // 附近有多台同型号耳机时（办公室常见）分不清哪台是自己的，
                    // 随便挑一台回写会让那台的电量在原生值和它自己的广播值之间来回跳
                    if cands.len() > 1 {
                        debug!(
                            "附近 {} 台设备都能对上 addr={address}，无法确定目标，不回写 BLE 轨迹: {cands:?}",
                            cands.len()
                        );
                    }
                    if cands.len() == 1 {
                        cands.into_iter().next()
                    } else {
                        None
                    }
                };
                if let Some(dev_id) = resolved_id {
                    debug!("通过 BindingStore 解析补丁目标 addr={address} -> dev={dev_id}");
                    let mut eng = engine.lock().unwrap();
                    updated_event = eng.apply_state_patch(&dev_id, patch.clone());
                }
            }
        }
    }

    if let Some(ev) = updated_event {
        listener.on_event(ev.into());
    }
    if emit_control_event {
        listener.on_event(FfiEngineEvent::ControlStateChanged {
            address: norm_mac,
            patch: patch.into(),
        });
    }
}

impl SessionCallback {
    fn dispatch_outputs(
        &self,
        outputs: Vec<DriverOutput>,
        channel: Option<&dyn ClassicChannel>,
        ready_flag: &mut bool,
        pending: &mut VecDeque<DeviceCommand>,
        session: &mut dyn ControlSession,
    ) -> Vec<StatePatch> {
        let mut patches = Vec::new();
        for out in outputs {
            match out {
                DriverOutput::Send(bytes) => {
                    if let Some(ch) = channel {
                        debug!("控制通道发送 mac={} {} 字节", self.mac_key, bytes.len());
                        if let Err(e) = ch.send(bytes) {
                            error!("控制通道发送失败 mac={}: {e}", self.mac_key);
                        }
                    }
                }
                DriverOutput::Ready => {
                    info!(
                        "控制会话就绪 mac={}，待发指令 {} 条",
                        self.mac_key,
                        pending.len()
                    );
                    *ready_flag = true;
                    // 握手/鉴权就绪后立刻把排队的指令发出去
                    while let Some(cmd) = pending.pop_front() {
                        for next_out in session.command(cmd) {
                            match next_out {
                                DriverOutput::Send(bytes) => {
                                    if let Some(ch) = channel {
                                        if let Err(e) = ch.send(bytes) {
                                            error!("排队指令发送失败 mac={}: {e}", self.mac_key);
                                        }
                                    }
                                }
                                DriverOutput::StateChanged(patch) => {
                                    patches.push(patch);
                                }
                                DriverOutput::Error(e) => {
                                    error!("排队指令报错 mac={}: {e}", self.mac_key);
                                }
                                DriverOutput::Ready => {}
                            }
                        }
                    }
                }
                DriverOutput::StateChanged(patch) => {
                    debug!("控制会话上报状态 mac={} patch={:?}", self.mac_key, patch);
                    patches.push(patch);
                }
                DriverOutput::Error(e) => {
                    error!("控制会话报错 mac={}: {e}", self.mac_key);
                }
            }
        }
        patches
    }
}

impl ChannelCallback for SessionCallback {
    fn on_data(&self, data: Vec<u8>) {
        let entry = {
            let guard = self.sessions.lock().unwrap();
            guard.get(&self.mac_key).cloned()
        };
        let Some(entry) = entry else { return };
        let patches = {
            let mut st = entry.lock().unwrap();
            let ActiveControlSession {
                session,
                channel,
                ready,
                pending_cmds,
                ..
            } = &mut *st;
            debug!("控制通道收到 mac={} {} 字节", self.mac_key, data.len());
            let outs = session.on_bytes(&data);
            let ch_ref = channel.as_deref();
            self.dispatch_outputs(outs, ch_ref, ready, pending_cmds, session.as_mut())
        };
        // 释放会话锁后再通知引擎与 UI，避免在持锁期间回调 HAL 或 listener
        for patch in patches {
            apply_patch_and_notify(
                &self.engine,
                &self.store,
                &self.hal,
                &self.listener,
                &self.mac_key,
                None,
                None,
                patch,
                true,
            );
        }
    }

    fn on_closed(&self) {
        info!("控制通道已关闭 mac={}", self.mac_key);
        self.sessions.lock().unwrap().remove(&self.mac_key);
    }
}

#[derive(uniffi::Object)]
pub struct LidPopRuntime {
    rt: tokio::runtime::Runtime,
    config_path: PathBuf,
    bindings_path: PathBuf,
    engine: Arc<Mutex<ProximityEngine>>,
    store: Arc<Mutex<BindingStore>>,
    battery_store: Arc<Mutex<BatteryStore>>,
    hal: Arc<dyn PlatformHal>,
    listener: Arc<dyn FfiEventListener>,
    scan_task: Arc<Mutex<Option<JoinHandle<()>>>>,
    sessions: Arc<Mutex<HashMap<String, Arc<Mutex<ActiveControlSession>>>>>,
}

#[uniffi::export]
impl LidPopRuntime {
    #[uniffi::constructor]
    pub fn new(
        config_dir: Option<String>,
        hal: Arc<dyn FfiPlatformHal>,
        listener: Arc<dyn FfiEventListener>,
    ) -> Result<Arc<Self>, FfiError> {
        let dir = config_dir
            .filter(|s| !s.trim().is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(default_data_dir);
        let config_path = dir.join("config.json");
        let bindings_path = dir.join("bindings.json");

        let config = AppConfig::load_or_default(&config_path)
            .map_err(|e| FfiError::Config { msg: e.to_string() })?;
        let store = BindingStore::load_or_default(&bindings_path)
            .map_err(|e| FfiError::Config { msg: e.to_string() })?;

        info!(
            "运行时初始化 配置目录={} 已有绑定={}",
            dir.display(),
            store.list().len()
        );
        debug!("当前配置: {:?}", config);
        let rt = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .map_err(|e| FfiError::Runtime { msg: e.to_string() })?;

        let mut engine = ProximityEngine::with_builtins(config);
        engine.set_bound_device_ids(store.list().into_iter().map(|b| b.device_id));

        Ok(Arc::new(Self {
            rt,
            config_path,
            bindings_path,
            engine: Arc::new(Mutex::new(engine)),
            store: Arc::new(Mutex::new(store)),
            battery_store: Arc::new(Mutex::new(BatteryStore::new(dir.join("battery")))),
            hal: Arc::new(FfiHalAdapter::new(hal)),
            listener,
            scan_task: Arc::new(Mutex::new(None)),
            sessions: Arc::new(Mutex::new(HashMap::new())),
        }))
    }

    pub fn start(&self) -> Result<(), FfiError> {
        let mut slot = self.scan_task.lock().unwrap();
        if slot.is_some() {
            debug!("扫描任务已在运行，忽略重复启动");
            return Ok(());
        }

        let (mut rx, handle) = self.rt.block_on(BleScanner::start_scan()).map_err(|e| {
            error!("启动扫描失败: {e}");
            FfiError::Runtime { msg: e.to_string() }
        })?;

        let engine = Arc::clone(&self.engine);
        let listener = Arc::clone(&self.listener);
        let task = self.rt.spawn(async move {
            let mut ticker = tokio::time::interval(Duration::from_millis(500));
            loop {
                tokio::select! {
                    _ = ticker.tick() => {
                        let ts = now_ms();
                        let events = engine.lock().unwrap().tick(ts);
                        for ev in events {
                            listener.on_event(ev.into());
                        }
                    }
                    maybe = rx.recv() => {
                        let Some(pkt) = maybe else {
                            error!("广播通道意外关闭，扫描任务退出");
                            break;
                        };
                        let ts = pkt.timestamp_ms;
                        let mut events = {
                            let mut eng = engine.lock().unwrap();
                            let mut all = eng.tick(ts);
                            all.extend(eng.handle_packet(&pkt));
                            all
                        };
                        for ev in events.drain(..) {
                            listener.on_event(ev.into());
                        }
                    }
                }
            }
            handle.stop().await;
        });

        *slot = Some(task);
        Ok(())
    }

    pub fn stop(&self) {
        info!("停止运行时：中止扫描并关闭所有控制通道");
        if let Some(task) = self.scan_task.lock().unwrap().take() {
            task.abort();
        }
        let entries: Vec<_> = self
            .sessions
            .lock()
            .unwrap()
            .drain()
            .map(|(_, v)| v)
            .collect();
        for entry in entries {
            if let Some(ch) = entry.lock().unwrap().channel.take() {
                let _ = ch.close();
            }
        }
    }

    pub fn connect(&self, device_id_or_address: String) -> Result<String, FfiError> {
        info!("连接请求: {device_id_or_address}");
        let paired = self
            .hal
            .list_paired_devices()
            .inspect_err(|e| error!("连接失败，读取已配对列表出错: {e}"))?;
        debug!("已配对设备 {} 台", paired.len());
        let (target, popup_id) = self
            .resolve_target(&device_id_or_address, &paired)
            .inspect_err(|e| error!("连接失败，解析目标 {device_id_or_address}: {e}"))?;
        debug!(
            "连接目标 name={} addr={} connected={} popup_id={:?}",
            target.name, target.address, target.connected, popup_id
        );
        self.hal
            .connect_classic(target.address.clone())
            .inspect_err(|e| error!("经典蓝牙连接失败 {}: {e}", target.name))?;
        // 经典蓝牙刚连上时 macOS 注册 CoreAudio A2DP 设备有 1~2 秒延迟，最多等 3 秒（每 300ms 试一次）
        let mut last_err = None;
        for attempt in 0..=10 {
            match self.hal.set_default_audio_output(target.address.clone()) {
                Ok(()) => {
                    last_err = None;
                    break;
                }
                Err(HalError::DeviceNotFound(m) | HalError::AudioEndpointNotFound(m))
                    if attempt < 10 =>
                {
                    debug!("切输出第 {attempt} 次未找到音频端点，300ms 后重试: {m}");
                    last_err = Some(HalError::AudioEndpointNotFound(m));
                    std::thread::sleep(Duration::from_millis(300));
                }
                Err(e) => {
                    error!("连接后切换输出失败 {}: {e}", target.name);
                    return Err(e.into());
                }
            }
        }
        if let Some(e) = last_err {
            error!("连接后切换输出超时 {}: {e}", target.name);
            return Err(e.into());
        }
        info!("连接并切换输出成功: {}", target.name);

        if let Some(dev_id) = popup_id {
            self.dismiss_popup(dev_id, FfiDismissReason::Connected);
        }
        Ok(target.name)
    }

    pub fn set_audio_output(&self, device_hint: String) -> Result<(), FfiError> {
        info!("切换输出请求: {device_hint}");
        self.hal
            .set_default_audio_output(device_hint.clone())
            .inspect_err(|e| error!("切换输出失败 {device_hint}: {e}"))
            .map_err(Into::into)
    }

    pub fn set_noise_mode(
        &self,
        device_id_or_address: String,
        mode: FfiAncMode,
    ) -> Result<(), FfiError> {
        info!("切换降噪请求: {device_id_or_address} -> {mode:?}");
        let paired = self
            .hal
            .list_paired_devices()
            .inspect_err(|e| error!("切换降噪失败，读取已配对列表出错: {e}"))?;
        let (target, matched_dev) = self
            .resolve_target_with_state(&device_id_or_address, &paired)
            .inspect_err(|e| error!("切换降噪失败，解析目标 {device_id_or_address}: {e}"))?;
        let (brand, transport, model_id) =
            self.infer_brand_transport_and_model(&target, matched_dev.as_ref());
        let core_mode = mode.into();
        debug!(
            "降噪目标 name={} addr={} brand={} model={model_id:?} transport={:?}",
            target.name, target.address, brand, transport
        );

        // 平台原生适配优先（例如 macOS 上由系统控制中心/bluetoothd 独占 L2CAP 0x1001 时）
        if self.hal.supports_native_control(&transport) {
            debug!("走平台原生降噪路径");
            if let Some(patch) = self
                .hal
                .set_native_noise_mode(target.address.clone(), core_mode)
                .inspect_err(|e| error!("原生切换降噪失败 {}: {e}", target.name))?
            {
                self.apply_patch_for_target(
                    &target.address,
                    matched_dev.as_ref().map(|d| d.id.as_str()),
                    &paired,
                    patch,
                );
            }
            return Ok(());
        }

        debug!("走经典蓝牙控制通道降噪路径");
        let cmd = DeviceCommand::SetNoiseMode {
            mode: core_mode,
            level: None,
        };
        self.send_channel_command(&target, &brand, model_id.as_deref(), transport, cmd)
            .inspect_err(|e| error!("通道切换降噪失败 {}: {e}", target.name))
    }

    pub fn set_noise_level(
        &self,
        device_id_or_address: String,
        mode: FfiAncMode,
        level: u8,
    ) -> Result<(), FfiError> {
        info!("切换降噪档位请求: {device_id_or_address} -> {mode:?} level={level}");
        let paired = self
            .hal
            .list_paired_devices()
            .inspect_err(|e| error!("切换降噪档位失败，读取已配对列表出错: {e}"))?;
        let (target, matched_dev) = self
            .resolve_target_with_state(&device_id_or_address, &paired)
            .inspect_err(|e| error!("切换降噪档位失败，解析目标 {device_id_or_address}: {e}"))?;
        let (brand, transport, model_id) =
            self.infer_brand_transport_and_model(&target, matched_dev.as_ref());
        if self.hal.supports_native_control(&transport) {
            return Err(FfiError::Unsupported {
                msg: "Native control does not support noise level selection".into(),
            });
        }
        let cmd = DeviceCommand::SetNoiseMode {
            mode: mode.into(),
            level: Some(level),
        };
        self.send_channel_command(&target, &brand, model_id.as_deref(), transport, cmd)
            .inspect_err(|e| error!("通道切换降噪档位失败 {}: {e}", target.name))
    }

    pub fn set_toggle(
        &self,
        device_id_or_address: String,
        key: String,
        enabled: bool,
    ) -> Result<(), FfiError> {
        info!("切换开关请求: {device_id_or_address} {key}={enabled}");
        let paired = self
            .hal
            .list_paired_devices()
            .inspect_err(|e| error!("切换开关失败，读取已配对列表出错: {e}"))?;
        let (target, matched_dev) = self
            .resolve_target_with_state(&device_id_or_address, &paired)
            .inspect_err(|e| error!("切换开关失败，解析目标 {device_id_or_address}: {e}"))?;
        let (brand, transport, model_id) =
            self.infer_brand_transport_and_model(&target, matched_dev.as_ref());

        if self.hal.supports_native_control(&transport) {
            if let Some(patch) = self
                .hal
                .set_native_toggle(target.address.clone(), key.clone(), enabled)
                .inspect_err(|e| error!("原生切换开关失败 {} {key}: {e}", target.name))?
            {
                self.apply_patch_for_target(
                    &target.address,
                    matched_dev.as_ref().map(|d| d.id.as_str()),
                    &paired,
                    patch,
                );
            }
            return Ok(());
        }

        self.send_channel_command(
            &target,
            &brand,
            model_id.as_deref(),
            transport,
            DeviceCommand::SetToggle { key, enabled },
        )
        .inspect_err(|e| error!("通道切换开关失败 {}: {e}", target.name))
    }

    pub fn refresh_native_state(&self, device_id_or_address: String) -> Option<FfiStatePatch> {
        debug!("刷新原生状态: {device_id_or_address}");
        let paired = self.hal.list_paired_devices().ok()?;
        let (target, matched_dev) = self
            .resolve_target_with_state(&device_id_or_address, &paired)
            .inspect_err(|e| debug!("刷新原生状态跳过，解析目标失败: {e}"))
            .ok()?;
        let (brand, transport, model_id) =
            self.infer_brand_transport_and_model(&target, matched_dev.as_ref());

        // Apple/Beats 原生控制路径：直接查询 CoreAudio 'lstm' / IOBluetooth 状态
        if self.hal.supports_native_control(&transport) {
            let Some(patch) = self.hal.query_native_state(target.address.clone()) else {
                debug!("原生状态查询无结果 {}", target.name);
                return None;
            };
            debug!("原生状态 {}: {:?}", target.name, patch);
            let ffi_patch: FfiStatePatch = patch.clone().into();
            self.apply_patch_for_target(
                &target.address,
                matched_dev.as_ref().map(|d| d.id.as_str()),
                &paired,
                patch,
            );
            return Some(ffi_patch);
        }

        // 经典蓝牙控制通道（如小米 RFCOMM）：已连接时静默建立会话握手，触发耳机主动上报当前降噪与电量
        if target.connected {
            self.ensure_control_session_quietly(&target, &brand, model_id.as_deref(), transport);
        }
        None
    }

    pub fn dismiss_popup(&self, device_id: String, reason: FfiDismissReason) {
        let ts = now_ms();
        let events =
            self.engine
                .lock()
                .unwrap()
                .dismiss_popup(&device_id, DismissReason::from(reason), ts);
        for ev in events {
            self.listener.on_event(ev.into());
        }
    }

    pub fn update_config(&self, config: FfiAppConfig) -> Result<(), FfiError> {
        let core_cfg: AppConfig = config
            .try_into()
            .inspect_err(|e| error!("配置校验失败: {e}"))?;
        core_cfg.save(&self.config_path).map_err(|e| {
            error!("保存配置失败 {}: {e}", self.config_path.display());
            FfiError::Config { msg: e.to_string() }
        })?;
        info!("配置已保存: {}", self.config_path.display());
        self.engine.lock().unwrap().update_config(core_cfg);
        Ok(())
    }

    pub fn get_config(&self) -> FfiAppConfig {
        self.engine.lock().unwrap().config().clone().into()
    }

    pub fn list_devices(&self) -> Vec<FfiHeadphoneState> {
        self.engine
            .lock()
            .unwrap()
            .devices()
            .into_iter()
            .map(Into::into)
            .collect()
    }

    pub fn list_paired_devices(&self) -> Result<Vec<FfiPairedDevice>, FfiError> {
        self.hal
            .list_paired_devices()
            .map(|v| v.into_iter().map(Into::into).collect())
            .map_err(Into::into)
    }

    pub fn list_bindings(&self) -> Vec<FfiDeviceBinding> {
        self.store
            .lock()
            .unwrap()
            .list()
            .into_iter()
            .map(Into::into)
            .collect()
    }

    pub fn bind_device(
        &self,
        device_id: String,
        paired_address: String,
        paired_name: String,
    ) -> Result<(), FfiError> {
        info!("绑定设备 {device_id} <-> {paired_name} ({paired_address})");
        {
            let mut store = self.store.lock().unwrap();
            store.bind(DeviceBinding {
                device_id,
                paired_address,
                paired_name,
                custom_name: None,
                last_bound_ms: now_ms(),
            });
            store
                .save(&self.bindings_path)
                .map_err(|e| FfiError::Config { msg: e.to_string() })?;
        }
        self.sync_bound_device_ids();
        Ok(())
    }

    pub fn unbind_device(&self, device_id: String) -> Result<(), FfiError> {
        info!("解绑设备 {device_id}");
        {
            let mut store = self.store.lock().unwrap();
            store.unbind(&device_id);
            store
                .save(&self.bindings_path)
                .map_err(|e| FfiError::Config { msg: e.to_string() })?;
        }
        self.sync_bound_device_ids();
        Ok(())
    }

    pub fn record_battery_sample(&self, input: FfiBatterySampleInput) -> bool {
        let enabled = self.is_battery_collection_enabled();
        match self
            .battery_store
            .lock()
            .unwrap()
            .record_sample(input.into(), enabled)
        {
            Ok(written) => written,
            Err(e) => {
                error!("记录电池采样失败: {e}");
                false
            }
        }
    }

    pub fn record_battery_system_event(&self, kind: FfiSampleEventKind) {
        let enabled = self.is_battery_collection_enabled();
        if let Err(e) =
            self.battery_store
                .lock()
                .unwrap()
                .record_system_event(kind.into(), now_ms(), enabled)
        {
            error!("记录电池系统事件失败: {e}");
        }
    }

    pub fn list_battery_devices(&self) -> Vec<FfiBatteryDeviceSummary> {
        self.battery_store
            .lock()
            .unwrap()
            .list_devices(now_ms())
            .into_iter()
            .map(Into::into)
            .collect()
    }

    pub fn get_battery_report(&self, mac: String, range: FfiBatteryTimeRange) -> FfiBatteryReport {
        self.battery_store
            .lock()
            .unwrap()
            .get_report(&mac, range.into(), now_ms())
            .into()
    }

    pub fn get_battery_session_timeline(
        &self,
        mac: String,
        session_start_ms: u64,
        session_end_ms: u64,
    ) -> FfiSessionTimelineSlice {
        self.battery_store
            .lock()
            .unwrap()
            .get_session_timeline(&mac, session_start_ms, session_end_ms)
            .into()
    }

    pub fn estimate_live_battery(
        &self,
        mac: String,
        input: FfiLiveBatteryInput,
        range: FfiBatteryTimeRange,
    ) -> FfiLiveBatteryEstimate {
        self.battery_store
            .lock()
            .unwrap()
            .estimate_live_battery(&mac, &input.into(), range.into(), now_ms())
            .into()
    }

    pub fn get_battery_report_with_live(
        &self,
        mac: String,
        range: FfiBatteryTimeRange,
        live_input: Option<FfiLiveBatteryInput>,
    ) -> FfiBatteryReportWithLive {
        let core_input = live_input.map(Into::into);
        let (report, live) = self.battery_store.lock().unwrap().get_report_with_live(
            &mac,
            range.into(),
            core_input.as_ref(),
            now_ms(),
        );
        FfiBatteryReportWithLive {
            report: report.into(),
            live_estimate: live.map(Into::into),
        }
    }

    pub fn is_battery_collection_enabled(&self) -> bool {
        self.engine
            .lock()
            .unwrap()
            .config()
            .battery_collection_enabled
    }

    pub fn set_battery_collection_enabled(&self, enabled: bool) -> Result<(), FfiError> {
        let mut cfg = self.engine.lock().unwrap().config().clone();
        cfg.battery_collection_enabled = enabled;
        cfg.save(&self.config_path).map_err(|e| {
            error!("保存电池采集开关失败: {e}");
            FfiError::Config { msg: e.to_string() }
        })?;
        self.engine.lock().unwrap().update_config(cfg);
        info!("电池数据采集开关已更新: {enabled}");
        Ok(())
    }

    pub fn reset_battery_baseline(&self, mac: String) -> Result<(), FfiError> {
        self.battery_store
            .lock()
            .unwrap()
            .reset_baseline(&mac, now_ms())
            .map_err(|e| FfiError::Config { msg: e.to_string() })
    }

    pub fn set_battery_session_excluded(
        &self,
        mac: String,
        session_start_ms: u64,
        excluded: bool,
    ) -> Result<(), FfiError> {
        self.battery_store
            .lock()
            .unwrap()
            .set_session_excluded(&mac, session_start_ms, excluded)
            .map_err(|e| FfiError::Config { msg: e.to_string() })
    }

    pub fn export_battery_data(
        &self,
        mac: String,
        format: FfiBatteryExportFormat,
    ) -> Result<String, FfiError> {
        self.battery_store
            .lock()
            .unwrap()
            .export_device(&mac, format.into(), now_ms())
            .map_err(|e| FfiError::Runtime { msg: e.to_string() })
    }

    pub fn clear_battery_data(&self, mac: String) -> Result<(), FfiError> {
        self.battery_store
            .lock()
            .unwrap()
            .clear_device(&mac)
            .map_err(|e| FfiError::Runtime { msg: e.to_string() })
    }
}

impl LidPopRuntime {
    /// 把绑定表里的 device_id 同步给核心引擎（独立取锁，避免与 store 锁嵌套死锁）
    fn sync_bound_device_ids(&self) {
        let ids: Vec<String> = self
            .store
            .lock()
            .unwrap()
            .list()
            .into_iter()
            .map(|b| b.device_id)
            .collect();
        self.engine.lock().unwrap().set_bound_device_ids(ids);
    }
}

impl LidPopRuntime {
    fn infer_brand_transport_and_model(
        &self,
        paired: &PairedDeviceInfo,
        state: Option<&HeadphoneState>,
    ) -> (String, TransportKind, Option<String>) {
        let binding = self
            .store
            .lock()
            .unwrap()
            .find_by_address(&paired.address)
            .cloned();
        infer_brand_transport_and_model(paired, state, binding.as_ref())
    }

    fn send_channel_command(
        &self,
        target: &PairedDeviceInfo,
        brand: &str,
        model_id: Option<&str>,
        transport: TransportKind,
        cmd: DeviceCommand,
    ) -> Result<(), FfiError> {
        let mac_key = normalize_mac(&target.address);

        // 已建链就直接用现有会话
        let existing = self.sessions.lock().unwrap().get(&mac_key).cloned();
        if let Some(entry) = existing {
            let mut st = entry.lock().unwrap();
            debug!("复用控制会话 mac={mac_key} ready={}", st.ready);
            if st.ready {
                let outs = st.session.command(cmd);
                return send_outputs(outs, st.channel.as_deref());
            }
            st.pending_cmds.push_back(cmd);
            return Ok(());
        }

        // 未建链：创建会话并打开经典通道
        debug!(
            "新建控制会话 mac={mac_key} brand={brand} model={model_id:?} transport={transport:?}"
        );
        let Some(session) = DriverRegistry::with_builtins().create_session(brand, model_id) else {
            error!("不支持的品牌，无法创建控制会话: {brand}");
            return Err(FfiError::Unsupported {
                msg: format!("Unsupported control session for brand: {brand}"),
            });
        };

        let mut pending = VecDeque::new();
        pending.push_back(cmd);
        let entry = Arc::new(Mutex::new(ActiveControlSession {
            session,
            channel: None,
            ready: false,
            pending_cmds: pending,
        }));
        // 先占位进表，防止通道刚打开就收到回调找不到会话
        self.sessions
            .lock()
            .unwrap()
            .insert(mac_key.clone(), Arc::clone(&entry));

        let cb = Box::new(SessionCallback {
            mac_key: mac_key.clone(),
            sessions: Arc::clone(&self.sessions),
            engine: Arc::clone(&self.engine),
            store: Arc::clone(&self.store),
            hal: Arc::clone(&self.hal),
            listener: Arc::clone(&self.listener),
        });
        let ch = match self.hal.open_channel(target.address.clone(), transport, cb) {
            Ok(ch) => ch,
            Err(e) => {
                error!("打开控制通道失败 mac={mac_key}: {e}");
                self.sessions.lock().unwrap().remove(&mac_key);
                return Err(e.into());
            }
        };

        let mut st = entry.lock().unwrap();
        let open_outs = st.session.on_open();
        let res = send_outputs(open_outs, Some(ch.as_ref()));
        st.channel = Some(ch);
        res
    }

    /// 静默确保控制会话已建立并发送握手帧，失败时不弹错，仅用于刚连接时拉取当前降噪状态
    fn ensure_control_session_quietly(
        &self,
        target: &PairedDeviceInfo,
        brand: &str,
        model_id: Option<&str>,
        transport: TransportKind,
    ) {
        if matches!(
            transport,
            TransportKind::None | TransportKind::BleGatt { .. }
        ) {
            return;
        }
        let mac_key = normalize_mac(&target.address);
        if self.sessions.lock().unwrap().contains_key(&mac_key) {
            return;
        }
        let Some(session) = DriverRegistry::with_builtins().create_session(brand, model_id) else {
            return;
        };
        let entry = Arc::new(Mutex::new(ActiveControlSession {
            session,
            channel: None,
            ready: false,
            pending_cmds: VecDeque::new(),
        }));
        self.sessions
            .lock()
            .unwrap()
            .insert(mac_key.clone(), Arc::clone(&entry));

        let cb = Box::new(SessionCallback {
            mac_key: mac_key.clone(),
            sessions: Arc::clone(&self.sessions),
            engine: Arc::clone(&self.engine),
            store: Arc::clone(&self.store),
            hal: Arc::clone(&self.hal),
            listener: Arc::clone(&self.listener),
        });
        debug!("静默建立控制会话 mac={mac_key} brand={brand}");
        let ch = match self.hal.open_channel(target.address.clone(), transport, cb) {
            Ok(ch) => ch,
            Err(e) => {
                // 静默路径不打扰用户，但失败原因要留在日志里
                error!("静默建立控制通道失败 mac={mac_key}: {e}");
                self.sessions.lock().unwrap().remove(&mac_key);
                return;
            }
        };
        let mut st = entry.lock().unwrap();
        let open_outs = st.session.on_open();
        let _ = send_outputs(open_outs, Some(ch.as_ref()));
        st.channel = Some(ch);
    }

    fn apply_patch_for_target(
        &self,
        address: &str,
        matched_id: Option<&str>,
        paired: &[PairedDeviceInfo],
        patch: StatePatch,
    ) {
        apply_patch_and_notify(
            &self.engine,
            &self.store,
            &self.hal,
            &self.listener,
            address,
            matched_id,
            Some(paired),
            patch,
            false,
        );
    }

    fn resolve_target(
        &self,
        key: &str,
        paired: &[PairedDeviceInfo],
    ) -> Result<(PairedDeviceInfo, Option<String>), FfiError> {
        let (target, dev) = self.resolve_target_with_state(key, paired)?;
        Ok((target, dev.map(|d| d.id)))
    }

    fn resolve_target_with_state(
        &self,
        key: &str,
        paired: &[PairedDeviceInfo],
    ) -> Result<(PairedDeviceInfo, Option<HeadphoneState>), FfiError> {
        // 1. 先按引擎识别出的设备 ID 匹配
        let devices = self.engine.lock().unwrap().devices();
        if let Some(dev) = devices.into_iter().find(|d| d.id == key) {
            let res = self.store.lock().unwrap().resolve(&dev, paired);
            return match res {
                BindingResolution::Matched(p) => Ok((p, Some(dev))),
                BindingResolution::Ambiguous(_) => {
                    Err(FfiError::AmbiguousDevice { name: dev.name })
                }
                BindingResolution::Unmatched => Err(FfiError::DeviceNotPaired { name: dev.name }),
            };
        }

        // 2. 仅按精确归一化 MAC 地址在已配对列表里找（严禁按名称模糊匹配）
        let norm = normalize_mac(key);
        if let Some(p) = paired.iter().find(|p| normalize_mac(&p.address) == norm) {
            return Ok((p.clone(), None));
        }

        Err(FfiError::DeviceNotFound {
            msg: key.to_string(),
        })
    }
}

/// 严格按硬件与协议标识判定品牌、传输层和型号（严禁依赖设备 name）
fn infer_brand_transport_and_model(
    paired: &PairedDeviceInfo,
    state: Option<&HeadphoneState>,
    binding: Option<&DeviceBinding>,
) -> (String, TransportKind, Option<String>) {
    // 1. 活跃 BLE 广播状态优先（携带精确协议解析结果与型号）
    if let Some(st) = state {
        return (
            st.brand.clone(),
            st.capabilities.control_transport.clone(),
            st.model_id.clone(),
        );
    }
    // 2. 精确 MAC 命中的持久化绑定记录
    if let Some(b) = binding {
        let mut parts = b.device_id.split(':');
        if let Some(prefix) = parts.next() {
            if prefix.eq_ignore_ascii_case("apple") {
                let model = parts
                    .next()
                    .and_then(|s| u16::from_str_radix(s, 16).ok())
                    .map(|m| format!("0x{m:04X}"));
                return ("apple".into(), TransportKind::L2cap { psm: 0x1001 }, model);
            }
        }
        if let Some((vid, pid)) = parse_xiaomi_device_id(&b.device_id) {
            let model = Some(format!("0x{pid:04X}"));
            let transport = if is_standard_rcsp_device(vid, pid) {
                TransportKind::Rfcomm {
                    service_uuid: XIAOAI_SERVICE_UUID.to_string(),
                    fallback_channel: Some(24),
                }
            } else {
                TransportKind::None
            };
            return ("xiaomi".into(), transport, model);
        }
    }
    // 3. 系统上报的 Apple Vendor ID (0x004C)
    if paired.vendor_id == Some(0x004C) {
        let model = paired
            .product_id
            .filter(|&pid| (pid >> 8) == 0x20)
            .map(|pid| format!("0x{:04X}", pid.swap_bytes()));
        return ("apple".into(), TransportKind::L2cap { psm: 0x1001 }, model);
    }
    // 4. 小米标准 RCSP PnP VID/PID 或缓存的 SDP 服务 UUID
    if let Some((vid, pid)) = paired.vendor_id.zip(paired.product_id) {
        if is_non_generic_dialect(vid, pid) {
            return (
                "xiaomi".into(),
                TransportKind::None,
                Some(format!("0x{pid:04X}")),
            );
        }
        if is_standard_rcsp_device(vid, pid) {
            return (
                "xiaomi".into(),
                TransportKind::Rfcomm {
                    service_uuid: XIAOAI_SERVICE_UUID.to_string(),
                    fallback_channel: Some(24),
                },
                Some(format!("0x{pid:04X}")),
            );
        }
    }
    if paired.has_xiaomi_rcsp_sdp() {
        return (
            "xiaomi".into(),
            TransportKind::Rfcomm {
                service_uuid: XIAOAI_SERVICE_UUID.to_string(),
                fallback_channel: Some(24),
            },
            None,
        );
    }
    // 未知设备不强行兜底成特定品牌，避免对非耳机或未适配品牌误发协议指令
    ("unknown".into(), TransportKind::None, None)
}

fn send_outputs(
    outputs: Vec<DriverOutput>,
    ch: Option<&dyn ClassicChannel>,
) -> Result<(), FfiError> {
    for out in outputs {
        match out {
            DriverOutput::Send(bytes) => {
                if let Some(c) = ch {
                    c.send(bytes)?;
                }
            }
            DriverOutput::Error(e) => {
                return Err(FfiError::Platform { msg: e.to_string() });
            }
            _ => {}
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::hal_bridge::FfiChannelCallback;
    use crate::types::{FfiBatteryInfo, FfiEngineEvent, FfiTransportKind};

    struct MockListener {
        events: Mutex<Vec<FfiEngineEvent>>,
    }
    impl MockListener {
        fn new() -> Arc<Self> {
            Arc::new(Self {
                events: Mutex::new(Vec::new()),
            })
        }
    }
    impl FfiEventListener for MockListener {
        fn on_event(&self, event: FfiEngineEvent) {
            self.events.lock().unwrap().push(event);
        }
    }

    struct MockFfiHal {
        paired: Mutex<Vec<FfiPairedDevice>>,
        sent: Mutex<Vec<Vec<u8>>>,
        audio_out: Mutex<Option<String>>,
        audio_miss_times: Mutex<u32>,
        fail_open: Mutex<bool>,
        native_l2cap: Mutex<bool>,
        native_modes: Mutex<Vec<FfiAncMode>>,
        native_state: Mutex<Option<FfiStatePatch>>,
        cb: Mutex<Option<Arc<FfiChannelCallback>>>,
    }
    impl MockFfiHal {
        fn new(paired: Vec<FfiPairedDevice>) -> Arc<Self> {
            Arc::new(Self {
                paired: Mutex::new(paired),
                sent: Mutex::new(Vec::new()),
                audio_out: Mutex::new(None),
                audio_miss_times: Mutex::new(0),
                fail_open: Mutex::new(false),
                native_l2cap: Mutex::new(false),
                native_modes: Mutex::new(Vec::new()),
                native_state: Mutex::new(None),
                cb: Mutex::new(None),
            })
        }
    }
    impl FfiPlatformHal for MockFfiHal {
        fn list_paired_devices(&self) -> Result<Vec<FfiPairedDevice>, FfiError> {
            Ok(self.paired.lock().unwrap().clone())
        }
        fn connect_classic(&self, _address: String) -> Result<(), FfiError> {
            Ok(())
        }
        fn open_channel(
            &self,
            _address: String,
            _transport: FfiTransportKind,
            callback: Arc<FfiChannelCallback>,
        ) -> Result<u64, FfiError> {
            if *self.fail_open.lock().unwrap() {
                return Err(FfiError::ChannelOpenFailed {
                    msg: "模拟超时".into(),
                });
            }
            *self.cb.lock().unwrap() = Some(callback);
            Ok(1)
        }
        fn send_channel(&self, _channel_id: u64, data: Vec<u8>) -> Result<(), FfiError> {
            self.sent.lock().unwrap().push(data);
            Ok(())
        }
        fn close_channel(&self, _channel_id: u64) -> Result<(), FfiError> {
            Ok(())
        }
        fn set_default_audio_output(&self, device_hint: String) -> Result<(), FfiError> {
            let mut miss = self.audio_miss_times.lock().unwrap();
            if *miss > 0 {
                *miss -= 1;
                return Err(FfiError::AudioEndpointNotFound { hint: device_hint });
            }
            *self.audio_out.lock().unwrap() = Some(device_hint);
            Ok(())
        }
        fn query_system_battery(&self, _address: String) -> Option<FfiBatteryInfo> {
            None
        }
        fn supports_native_control(&self, transport: FfiTransportKind) -> bool {
            *self.native_l2cap.lock().unwrap()
                && matches!(transport, FfiTransportKind::L2cap { .. })
        }
        fn set_native_noise_mode(
            &self,
            _address: String,
            mode: FfiAncMode,
        ) -> Result<Option<FfiStatePatch>, FfiError> {
            self.native_modes.lock().unwrap().push(mode.clone());
            Ok(Some(FfiStatePatch {
                noise_control: Some(crate::types::FfiNoiseControlState {
                    mode,
                    level: None,
                    active_toggles: vec![],
                }),
                ..Default::default()
            }))
        }
        fn set_native_toggle(
            &self,
            _address: String,
            _key: String,
            _enabled: bool,
        ) -> Result<Option<FfiStatePatch>, FfiError> {
            Err(FfiError::Unsupported {
                msg: "原生暂不支持".into(),
            })
        }
        fn query_native_state(&self, _address: String) -> Option<FfiStatePatch> {
            self.native_state.lock().unwrap().clone()
        }
    }

    fn temp_dir(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!("lidpop-ffi-test-{tag}-{}", std::process::id()))
    }

    #[test]
    fn 默认配置不改_且能持久化更新() {
        let dir = temp_dir("cfg");
        let _ = std::fs::remove_dir_all(&dir);
        let hal = MockFfiHal::new(vec![]);
        let listener = MockListener::new();
        let rt = LidPopRuntime::new(Some(dir.to_string_lossy().into()), hal, listener).unwrap();
        let mut cfg = rt.get_config();
        assert_eq!(cfg.proximity.fast_trigger_rssi_dbm, -46);
        assert_eq!(cfg.proximity.normal_trigger_rssi_dbm, -56);
        assert_eq!(cfg.proximity.confirm_window_packets, 3);
        assert_eq!(cfg.proximity.confirm_window_max_ms, 2500);
        assert_eq!(cfg.proximity.popup_auto_dismiss_secs, 6);
        assert_eq!(cfg.proximity.cooldown_secs, 25);
        assert_eq!(cfg.proximity.absence_reset_secs, 7);

        cfg.local_host_mac = Some("02:00:00:aa:bb:cc".into());
        rt.update_config(cfg).unwrap();
        assert_eq!(rt.get_config().local_host_mac.as_deref(), Some("aa:bb:cc"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn 连接与切音频输出() {
        let dir = temp_dir("conn");
        let _ = std::fs::remove_dir_all(&dir);
        let hal = MockFfiHal::new(vec![FfiPairedDevice {
            name: "Redmi Buds 5 Pro".into(),
            address: "02:00:00:44:55:66".into(),
            connected: false,
            vendor_id: None,
            product_id: None,
            sdp_uuids: vec![XIAOAI_SERVICE_UUID.into()],
        }]);
        let rt = LidPopRuntime::new(
            Some(dir.to_string_lossy().into()),
            hal.clone(),
            MockListener::new(),
        )
        .unwrap();
        let name = rt.connect("02-00-00-44-55-66".into()).unwrap();
        assert_eq!(name, "Redmi Buds 5 Pro");
        assert_eq!(
            hal.audio_out.lock().unwrap().as_deref(),
            Some("02:00:00:44:55:66")
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn 降噪会话握手就绪后自动发出排队指令() {
        let dir = temp_dir("anc");
        let _ = std::fs::remove_dir_all(&dir);
        let hal = MockFfiHal::new(vec![FfiPairedDevice {
            name: "tori's headphones".into(),
            address: "02:00:00:11:22:33".into(),
            connected: true,
            vendor_id: Some(0x004C),
            product_id: Some(0x2017),
            sdp_uuids: vec![],
        }]);
        let rt = LidPopRuntime::new(
            Some(dir.to_string_lossy().into()),
            hal.clone(),
            MockListener::new(),
        )
        .unwrap();
        // 首次调用会先打开通道并发送 AAP 握手，同时把切通透指令排队
        rt.set_noise_mode("02:00:00:11:22:33".into(), FfiAncMode::Transparency)
            .unwrap();
        assert_eq!(hal.sent.lock().unwrap().len(), 1);
        // 注入握手回包 -> Ready 后自动补发特性开启、通知订阅以及排队中的通透指令
        let cb = hal.cb.lock().unwrap().clone().unwrap();
        cb.on_data(vec![0x01, 0x00, 0x04, 0x00]);
        let sent = hal.sent.lock().unwrap().clone();
        assert_eq!(sent.len(), 4);
        assert_eq!(sent[1], lidpop_core::driver::aap::AAP_SET_FEATURE_FLAGS);
        assert_eq!(sent[2], lidpop_core::driver::aap::AAP_REQUEST_NOTIFICATIONS);
        assert_eq!(
            sent[3],
            vec![0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x0D, 0x03, 0, 0, 0]
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn 原生_pal_接管_l2cap_不打开底层通道() {
        let dir = temp_dir("native-pal");
        let _ = std::fs::remove_dir_all(&dir);
        let hal = MockFfiHal::new(vec![FfiPairedDevice {
            name: "Beats Studio Pro".into(),
            address: "02:00:00:11:22:33".into(),
            connected: true,
            vendor_id: Some(0x004C),
            product_id: Some(0x2017),
            sdp_uuids: vec![],
        }]);
        *hal.native_l2cap.lock().unwrap() = true;
        *hal.native_state.lock().unwrap() = Some(FfiStatePatch {
            noise_control: Some(crate::types::FfiNoiseControlState {
                mode: FfiAncMode::NoiseCancellation,
                level: None,
                active_toggles: vec![],
            }),
            ..Default::default()
        });

        let rt = LidPopRuntime::new(
            Some(dir.to_string_lossy().into()),
            hal.clone(),
            MockListener::new(),
        )
        .unwrap();
        rt.set_noise_mode("02:00:00:11:22:33".into(), FfiAncMode::Transparency)
            .unwrap();
        // 原生接管时绝不调用 open_channel / send_channel
        assert!(hal.sent.lock().unwrap().is_empty());
        assert_eq!(
            hal.native_modes.lock().unwrap().as_slice(),
            &[FfiAncMode::Transparency]
        );
        assert!(rt
            .refresh_native_state("02:00:00:11:22:33".into())
            .is_some());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn 通道打开失败返回错误不缓存() {
        let dir = temp_dir("fail");
        let _ = std::fs::remove_dir_all(&dir);
        let hal = MockFfiHal::new(vec![FfiPairedDevice {
            name: "Beats Studio Pro".into(),
            address: "02:00:00:11:22:33".into(),
            connected: true,
            vendor_id: Some(0x004C),
            product_id: Some(0x2017),
            sdp_uuids: vec![],
        }]);
        *hal.fail_open.lock().unwrap() = true;
        let rt = LidPopRuntime::new(Some(dir.to_string_lossy().into()), hal, MockListener::new())
            .unwrap();
        let err = rt.set_noise_mode("02:00:00:11:22:33".into(), FfiAncMode::Off);
        assert!(matches!(err, Err(FfiError::ChannelOpenFailed { .. })));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn 绑定增删持久化() {
        let dir = temp_dir("bind");
        let _ = std::fs::remove_dir_all(&dir);
        let rt = LidPopRuntime::new(
            Some(dir.to_string_lossy().into()),
            MockFfiHal::new(vec![]),
            MockListener::new(),
        )
        .unwrap();
        rt.bind_device(
            "dev1".into(),
            "00:11:22:33:44:55".into(),
            "AirPods 2".into(),
        )
        .unwrap();
        assert_eq!(rt.list_bindings().len(), 1);
        rt.unbind_device("dev1".into()).unwrap();
        assert!(rt.list_bindings().is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn 等待系统注册音频输出_前两次未找到第三次成功() {
        let dir = temp_dir("wait-audio");
        let _ = std::fs::remove_dir_all(&dir);
        let hal = MockFfiHal::new(vec![FfiPairedDevice {
            name: "My Headphones".into(),
            address: "02:00:00:11:22:33".into(),
            connected: false,
            vendor_id: None,
            product_id: None,
            sdp_uuids: vec![],
        }]);
        *hal.audio_miss_times.lock().unwrap() = 2;
        let rt = LidPopRuntime::new(
            Some(dir.to_string_lossy().into()),
            hal.clone(),
            MockListener::new(),
        )
        .unwrap();
        let name = rt.connect("02:00:00:11:22:33".into()).unwrap();
        assert_eq!(name, "My Headphones");
        assert_eq!(
            hal.audio_out.lock().unwrap().as_deref(),
            Some("02:00:00:11:22:33")
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn 经典蓝牙已连接设备_静默刷新会发起握手且失败不报错() {
        let dir = temp_dir("quiet-sync");
        let _ = std::fs::remove_dir_all(&dir);
        let hal = MockFfiHal::new(vec![FfiPairedDevice {
            name: "自定义耳机".into(),
            address: "02:00:00:44:55:66".into(),
            connected: true,
            vendor_id: Some(0x0094),
            product_id: Some(0x0004),
            sdp_uuids: vec![XIAOAI_SERVICE_UUID.into()],
        }]);
        let rt = LidPopRuntime::new(
            Some(dir.to_string_lossy().into()),
            hal.clone(),
            MockListener::new(),
        )
        .unwrap();
        assert!(rt
            .refresh_native_state("02:00:00:44:55:66".into())
            .is_none());
        assert_eq!(hal.sent.lock().unwrap().len(), 1);

        // 通道打开失败时静默返回，不 panic 不污染状态
        let hal_fail = MockFfiHal::new(vec![FfiPairedDevice {
            name: "自定义耳机".into(),
            address: "02:00:00:44:55:66".into(),
            connected: true,
            vendor_id: Some(0x0094),
            product_id: Some(0x0004),
            sdp_uuids: vec![XIAOAI_SERVICE_UUID.into()],
        }]);
        *hal_fail.fail_open.lock().unwrap() = true;
        let rt_fail = LidPopRuntime::new(
            Some(dir.to_string_lossy().into()),
            hal_fail.clone(),
            MockListener::new(),
        )
        .unwrap();
        assert!(rt_fail
            .refresh_native_state("02:00:00:44:55:66".into())
            .is_none());
        assert!(hal_fail.sent.lock().unwrap().is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn 不按名字误判_samsung_buds_为小米_且改名后靠_sdp_或绑定精确识别() {
        let dir = temp_dir("no-name-detect");
        let _ = std::fs::remove_dir_all(&dir);
        let hal = MockFfiHal::new(vec![
            FfiPairedDevice {
                name: "Samsung Galaxy Buds 3".into(),
                address: "02:00:00:99:88:77".into(),
                connected: true,
                vendor_id: Some(0x0075),
                product_id: Some(0xA013),
                sdp_uuids: vec!["0x111e".into()],
            },
            FfiPairedDevice {
                name: "主力通勤".into(),
                address: "02:00:00:44:55:66".into(),
                connected: true,
                vendor_id: Some(0x0094),
                product_id: Some(0x0004),
                sdp_uuids: vec![],
            },
            FfiPairedDevice {
                name: "tori's 🎧".into(),
                address: "02:00:00:11:22:33".into(),
                connected: true,
                vendor_id: Some(0x004C),
                product_id: Some(0x2017),
                sdp_uuids: vec![],
            },
        ]);
        let rt = LidPopRuntime::new(
            Some(dir.to_string_lossy().into()),
            hal.clone(),
            MockListener::new(),
        )
        .unwrap();

        // Samsung Galaxy Buds 3 绝不能被当成小米发 RFCOMM 24
        let err = rt.set_noise_mode("02:00:00:99:88:77".into(), FfiAncMode::Off);
        assert!(matches!(err, Err(FfiError::Unsupported { .. })));
        assert!(hal.sent.lock().unwrap().is_empty());

        // 绑定 xiaomi:2717:506c:... 后，即使改名且无 SDP 也能精确识别并透传 model_id
        rt.bind_device(
            "xiaomi:2717:506c:a1b2c3d4e5".into(),
            "02:00:00:44:55:66".into(),
            "主力通勤".into(),
        )
        .unwrap();
        let (brand, transport, model_id) =
            rt.infer_brand_transport_and_model(&hal.paired.lock().unwrap()[1].clone().into(), None);
        assert_eq!(brand, "xiaomi");
        assert!(matches!(transport, TransportKind::Rfcomm { .. }));
        assert_eq!(model_id.as_deref(), Some("0x506C"));

        // 改名的 Apple 设备靠 vendor_id 0x004C 精确识别
        let (apple_brand, apple_tr, apple_model) =
            rt.infer_brand_transport_and_model(&hal.paired.lock().unwrap()[2].clone().into(), None);
        assert_eq!(apple_brand, "apple");
        assert_eq!(apple_tr, TransportKind::L2cap { psm: 0x1001 });
        assert_eq!(apple_model.as_deref(), Some("0x1720"));

        // 非通用方言设备（如 JLS18 / 安贝）即使缓存 SDP 含 0xFD2D 也绝不能穿透建标准 RCSP 会话
        for pid in [0x34BCu16, 0x34BFu16] {
            let dialect = PairedDeviceInfo {
                name: "Dialect Earbuds".into(),
                address: "02:00:00:aa:bb:cc".into(),
                connected: true,
                vendor_id: Some(0x2717),
                product_id: Some(pid),
                sdp_uuids: vec![XIAOAI_SERVICE_UUID.to_string()],
            };
            let (d_brand, d_tr, d_model) = rt.infer_brand_transport_and_model(&dialect, None);
            assert_eq!(d_brand, "xiaomi");
            assert_eq!(d_tr, TransportKind::None);
            assert_eq!(d_model.as_deref(), Some(format!("0x{pid:04X}")).as_deref());
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn 原生刷新不按名字回写未绑定的_apple_轨迹() {
        let dir = temp_dir("apple-no-guess");
        let _ = std::fs::remove_dir_all(&dir);
        let hal = MockFfiHal::new(vec![FfiPairedDevice {
            name: "Beats Studio Pro".into(),
            address: "02:00:00:11:22:33".into(),
            connected: true,
            vendor_id: Some(0x004C),
            product_id: Some(0x2017),
            sdp_uuids: vec![],
        }]);
        *hal.native_l2cap.lock().unwrap() = true;
        *hal.native_state.lock().unwrap() = Some(FfiStatePatch {
            noise_control: Some(crate::types::FfiNoiseControlState {
                mode: FfiAncMode::Transparency,
                level: None,
                active_toggles: vec![],
            }),
            ..Default::default()
        });
        let listener = MockListener::new();
        let rt = LidPopRuntime::new(
            Some(dir.to_string_lossy().into()),
            hal.clone(),
            listener.clone(),
        )
        .unwrap();

        // 喂入一包未绑定的 Beats BLE 广播（无 classic_mac、无手动绑定）
        let pkt = lidpop_core::model::RawBlePacket {
            timestamp_ms: 1000,
            event_kind: "manufacturer_data".into(),
            peripheral_id: "beats-uuid-1".into(),
            local_name: Some("LE-Beats".into()),
            rssi: Some(-60),
            tx_power: None,
            manufacturer_data: [(
                0x004C,
                "071901172000088007070404550f0faabbcc0000000000905cdbb2".into(),
            )]
            .into_iter()
            .collect(),
            service_data: Default::default(),
            services: vec![],
        };
        rt.engine.lock().unwrap().handle_packet(&pkt);

        let patch = rt.refresh_native_state("02:00:00:11:22:33".into());
        assert!(patch.is_some());
        let events = listener.events.lock().unwrap();
        assert!(!events
            .iter()
            .any(|e| matches!(e, FfiEngineEvent::DeviceUpdated { .. })));
        let devs = rt.list_devices();
        assert_eq!(devs.len(), 1);
        assert!(devs[0].noise_control.is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn 原生刷新精确回写已绑定的_apple_轨迹() {
        let dir = temp_dir("apple-bound-patch");
        let _ = std::fs::remove_dir_all(&dir);
        let hal = MockFfiHal::new(vec![FfiPairedDevice {
            name: "Beats Studio Pro".into(),
            address: "02:00:00:11:22:33".into(),
            connected: true,
            vendor_id: Some(0x004C),
            product_id: Some(0x2017),
            sdp_uuids: vec![],
        }]);
        *hal.native_l2cap.lock().unwrap() = true;
        *hal.native_state.lock().unwrap() = Some(FfiStatePatch {
            noise_control: Some(crate::types::FfiNoiseControlState {
                mode: FfiAncMode::Transparency,
                level: None,
                active_toggles: vec![],
            }),
            ..Default::default()
        });
        let listener = MockListener::new();
        let rt = LidPopRuntime::new(
            Some(dir.to_string_lossy().into()),
            hal.clone(),
            listener.clone(),
        )
        .unwrap();

        let pkt = lidpop_core::model::RawBlePacket {
            timestamp_ms: 1000,
            event_kind: "manufacturer_data".into(),
            peripheral_id: "beats-uuid-1".into(),
            local_name: Some("LE-Beats".into()),
            rssi: Some(-60),
            tx_power: None,
            manufacturer_data: [(
                0x004C,
                "071901172000088007070404550f0faabbcc0000000000905cdbb2".into(),
            )]
            .into_iter()
            .collect(),
            service_data: Default::default(),
            services: vec![],
        };
        rt.engine.lock().unwrap().handle_packet(&pkt);
        let dev_id = rt.list_devices()[0].id.clone();
        rt.bind_device(
            dev_id,
            "02:00:00:11:22:33".into(),
            "Beats Studio Pro".into(),
        )
        .unwrap();

        let patch = rt.refresh_native_state("02:00:00:11:22:33".into());
        assert!(patch.is_some());
        let events = listener.events.lock().unwrap();
        assert!(events.iter().any(|e| matches!(
            e,
            FfiEngineEvent::DeviceUpdated { device }
                if device.noise_control.as_ref().map(|n| &n.mode) == Some(&FfiAncMode::Transparency)
        )));
        let devs = rt.list_devices();
        assert_eq!(devs.len(), 1);
        assert_eq!(
            devs[0].noise_control.as_ref().map(|n| &n.mode),
            Some(&FfiAncMode::Transparency)
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn 控制通道推送模式变化_无_ble_轨迹也能发出_control_state_changed() {
        let dir = temp_dir("ctrl-no-ble");
        let _ = std::fs::remove_dir_all(&dir);
        let hal = MockFfiHal::new(vec![FfiPairedDevice {
            name: "Redmi Buds 5 Pro".into(),
            address: "02:00:00:44:55:66".into(),
            connected: true,
            vendor_id: Some(0x0094),
            product_id: Some(0x0004),
            sdp_uuids: vec![XIAOAI_SERVICE_UUID.into()],
        }]);
        let listener = MockListener::new();
        let rt = LidPopRuntime::new(
            Some(dir.to_string_lossy().into()),
            hal.clone(),
            listener.clone(),
        )
        .unwrap();

        // 不喂任何 BLE 包，只静默建立 RFCOMM 控制会话
        assert!(rt
            .refresh_native_state("02:00:00:44:55:66".into())
            .is_none());
        let cb = hal.cb.lock().unwrap().clone().unwrap();
        // 注入耳机主动上报的 0xF4 通透模式帧
        let f4_transparency = hex::decode("fedcbac7f400060404000b0200ef").unwrap();
        cb.on_data(f4_transparency);

        let events = listener.events.lock().unwrap();
        assert!(events.iter().any(|e| matches!(
            e,
            FfiEngineEvent::ControlStateChanged { address, patch }
                if address == "02:00:00:44:55:66"
                    && patch.noise_control.as_ref().map(|n| &n.mode) == Some(&FfiAncMode::Transparency)
        )));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn 控制通道推送模式变化_已绑定无_mac_广播也能同步更新轨迹与控制事件() {
        let dir = temp_dir("ctrl-ble-no-mac");
        let _ = std::fs::remove_dir_all(&dir);
        let hal = MockFfiHal::new(vec![FfiPairedDevice {
            name: "Redmi Buds 5 Pro".into(),
            address: "02:00:00:44:55:66".into(),
            connected: true,
            vendor_id: Some(0x0094),
            product_id: Some(0x0004),
            sdp_uuids: vec![XIAOAI_SERVICE_UUID.into()],
        }]);
        let listener = MockListener::new();
        let rt = LidPopRuntime::new(
            Some(dir.to_string_lossy().into()),
            hal.clone(),
            listener.clone(),
        )
        .unwrap();

        // 喂入一包仅含 0xFD2D 的广播（无 0xFF00，classic_mac 为 None），通过精确绑定关联
        let pkt = lidpop_core::model::RawBlePacket {
            timestamp_ms: 1000,
            event_kind: "service_data".into(),
            peripheral_id: "redmi-uuid-1".into(),
            local_name: None,
            rssi: Some(-60),
            tx_power: None,
            manufacturer_data: Default::default(),
            service_data: [(
                "0000fd2d-0000-1000-8000-00805f9b34fb".into(),
                "01010600b105d4adf2057400d0da64066c5017277f800100".into(),
            )]
            .into_iter()
            .collect(),
            services: vec![],
        };
        rt.engine.lock().unwrap().handle_packet(&pkt);
        let dev_id = rt.list_devices()[0].id.clone();
        rt.bind_device(
            dev_id,
            "02:00:00:44:55:66".into(),
            "Redmi Buds 5 Pro".into(),
        )
        .unwrap();

        assert!(rt
            .refresh_native_state("02:00:00:44:55:66".into())
            .is_none());
        let cb = hal.cb.lock().unwrap().clone().unwrap();
        let f4_transparency = hex::decode("fedcbac7f400060404000b0200ef").unwrap();
        cb.on_data(f4_transparency);

        let events = listener.events.lock().unwrap();
        assert!(events.iter().any(|e| matches!(
            e,
            FfiEngineEvent::DeviceUpdated { device }
                if device.noise_control.as_ref().map(|n| &n.mode) == Some(&FfiAncMode::Transparency)
        )));
        assert!(events.iter().any(|e| matches!(
            e,
            FfiEngineEvent::ControlStateChanged { address, patch }
                if address == "02:00:00:44:55:66"
                    && patch.noise_control.as_ref().map(|n| &n.mode) == Some(&FfiAncMode::Transparency)
        )));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn 未绑定无_mac_设备不会按名称匹配返回_device_not_paired() {
        let dir_unp = temp_dir("unpaired-dev");
        let _ = std::fs::remove_dir_all(&dir_unp);
        let hal = MockFfiHal::new(vec![FfiPairedDevice {
            name: "Beats Studio Pro".into(),
            address: "02:00:00:11:22:01".into(),
            connected: false,
            vendor_id: Some(0x004C),
            product_id: Some(0x2017),
            sdp_uuids: vec![],
        }]);
        let rt_unp = LidPopRuntime::new(
            Some(dir_unp.to_string_lossy().into()),
            hal,
            MockListener::new(),
        )
        .unwrap();

        let pkt = lidpop_core::model::RawBlePacket {
            timestamp_ms: 1000,
            event_kind: "manufacturer_data".into(),
            peripheral_id: "beats-uuid-amb".into(),
            local_name: Some("LE-Beats".into()),
            rssi: Some(-55),
            tx_power: None,
            manufacturer_data: [(
                0x004C,
                "071901172000088007070000550f0f0000000000000000905cdbb2".into(),
            )]
            .into_iter()
            .collect(),
            service_data: Default::default(),
            services: vec![],
        };
        rt_unp.engine.lock().unwrap().handle_packet(&pkt);
        let dev_id = rt_unp.list_devices()[0].id.clone();
        // 即使系统里有同名同型号设备，未绑定且无 classic_mac 时也绝不靠名称猜测匹配
        let err_unp = rt_unp.connect(dev_id);
        assert!(matches!(err_unp, Err(FfiError::DeviceNotPaired { .. })));
        let _ = std::fs::remove_dir_all(&dir_unp);
    }

    #[test]
    fn 通道超时及语义错误在_hal_与_ffi_间无损转换() {
        for is_l2cap in [true, false] {
            let hal_err = HalError::ChannelTimeoutBusy { is_l2cap };
            let ffi_err: FfiError = hal_err.clone().into();
            assert!(matches!(
                ffi_err,
                FfiError::ChannelTimeoutBusy { is_l2cap: v } if v == is_l2cap
            ));
            let back: HalError = ffi_err.into();
            assert_eq!(back, hal_err);
        }

        let disconn = HalError::DeviceDisconnected("aa:bb".into());
        let back_disconn: HalError = FfiError::from(disconn.clone()).into();
        assert_eq!(back_disconn, disconn);

        let ep = HalError::AudioEndpointNotFound("speaker".into());
        let back_ep: HalError = FfiError::from(ep.clone()).into();
        assert_eq!(back_ep, ep);
    }

    #[test]
    fn 绑定后弱信号开盖的_airpods_立即在引擎触发弹窗() {
        let dir = temp_dir("bind-lid-open");
        let _ = std::fs::remove_dir_all(&dir);
        let rt = LidPopRuntime::new(
            Some(dir.to_string_lossy().into()),
            MockFfiHal::new(vec![]),
            MockListener::new(),
        )
        .unwrap();

        rt.bind_device(
            "apple:0f20:own".into(),
            "02:00:00:11:22:33".into(),
            "AirPods".into(),
        )
        .unwrap();

        let pkt = lidpop_core::model::RawBlePacket {
            timestamp_ms: 1000,
            event_kind: "manufacturer_data".into(),
            peripheral_id: "own".into(),
            local_name: Some("AirPods".into()),
            rssi: Some(-66),
            tx_power: None,
            manufacturer_data: [(
                0x004C,
                "0719010f2074aab701000000000000000000000000000000000000".into(),
            )]
            .into_iter()
            .collect(),
            service_data: Default::default(),
            services: vec![],
        };
        let events = rt.engine.lock().unwrap().handle_packet(&pkt);
        assert!(events.iter().any(|e| matches!(
            e,
            lidpop_core::model::EngineEvent::PopupTriggered { device } if device.id == "apple:0f20:own"
        )));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn platform_错误往返转换不重复叠加前缀() {
        let orig = FfiError::Platform { msg: "abc".into() };
        let hal_err: HalError = orig.into();
        assert_eq!(hal_err, HalError::Platform("abc".into()));
        let back: FfiError = hal_err.into();
        assert!(matches!(back, FfiError::Platform { msg } if msg == "abc"));

        let timeout = HalError::ConnectTimeout("00:bb:43:7c:ba:2b".into());
        let ffi_timeout: FfiError = timeout.clone().into();
        assert!(matches!(
            &ffi_timeout,
            FfiError::ConnectTimeout { address } if address == "00:bb:43:7c:ba:2b"
        ));
        let back_timeout: HalError = ffi_timeout.into();
        assert_eq!(back_timeout, timeout);
    }

    #[test]
    fn 小米控制通道切换降噪档位与自适应开关() {
        use lidpop_core::driver::xiaomi_mma::{
            encode_mma_frame, xiaomi_auth_encrypt, MmaFrame, OPCODE_AUTH_INIT, OPCODE_AUTH_VERIFY,
            OPCODE_NOTIFY_DEVICE_CONFIG, OPCODE_SET_DEVICE_CONFIG, TYPE_DEV_REQ, TYPE_NOTIFY,
            TYPE_RESP,
        };

        let dir = temp_dir("xiaomi-level-auto");
        let _ = std::fs::remove_dir_all(&dir);
        let hal = MockFfiHal::new(vec![FfiPairedDevice {
            name: "Redmi Buds 5 Pro".into(),
            address: "02:00:00:44:55:66".into(),
            connected: true,
            vendor_id: Some(0x0094),
            product_id: Some(0x0004),
            sdp_uuids: vec![XIAOAI_SERVICE_UUID.into()],
        }]);
        let listener = MockListener::new();
        let rt = LidPopRuntime::new(
            Some(dir.to_string_lossy().into()),
            hal.clone(),
            listener.clone(),
        )
        .unwrap();

        // 静默建立会话并完成双向四步鉴权
        assert!(rt
            .refresh_native_state("02:00:00:44:55:66".into())
            .is_none());
        let init_req = hal.sent.lock().unwrap()[0].clone();
        let mut seed = [0u8; 16];
        seed.copy_from_slice(&init_req[9..25]);
        let cb = hal.cb.lock().unwrap().clone().unwrap();

        let mut p50 = vec![0x01];
        p50.extend_from_slice(&xiaomi_auth_encrypt(&seed));
        cb.on_data(encode_mma_frame(&MmaFrame {
            frame_type: TYPE_RESP,
            opcode: OPCODE_AUTH_INIT,
            status: Some(0x00),
            seq: 1,
            payload: p50,
        }));
        let mut c50 = vec![0x01];
        c50.extend_from_slice(&[0x55u8; 16]);
        cb.on_data(encode_mma_frame(&MmaFrame {
            frame_type: TYPE_DEV_REQ,
            opcode: OPCODE_AUTH_INIT,
            status: None,
            seq: 10,
            payload: c50,
        }));
        cb.on_data(encode_mma_frame(&MmaFrame {
            frame_type: TYPE_DEV_REQ,
            opcode: OPCODE_AUTH_VERIFY,
            status: None,
            seq: 11,
            payload: vec![0x01, 0x00],
        }));

        // 先模拟收到 ID 11 (1, 0)（降噪均衡档）
        cb.on_data(encode_mma_frame(&MmaFrame {
            frame_type: TYPE_NOTIFY,
            opcode: OPCODE_NOTIFY_DEVICE_CONFIG,
            status: None,
            seq: 12,
            payload: vec![0x04, 0x00, 0x0B, 0x01, 0x00],
        }));

        // 通过 FFI 切换降噪档位（轻度 = 1）
        hal.sent.lock().unwrap().clear();
        rt.set_noise_level("02:00:00:44:55:66".into(), FfiAncMode::NoiseCancellation, 1)
            .unwrap();
        {
            let sent = hal.sent.lock().unwrap();
            assert_eq!(sent.len(), 1);
            assert_eq!(sent[0][4], OPCODE_SET_DEVICE_CONFIG);
            assert_eq!(&sent[0][8..13], &[0x04, 0x00, 0x0B, 0x01, 0x01]);
        }

        // 模拟耳机回传 ID 11 (1, 1)
        cb.on_data(encode_mma_frame(&MmaFrame {
            frame_type: TYPE_NOTIFY,
            opcode: OPCODE_NOTIFY_DEVICE_CONFIG,
            status: None,
            seq: 13,
            payload: vec![0x04, 0x00, 0x0B, 0x01, 0x01],
        }));

        // 通过 FFI 开启 auto_noise，然后模拟耳机回 0xF2 成功 ACK
        hal.sent.lock().unwrap().clear();
        rt.set_toggle("02:00:00:44:55:66".into(), "auto_noise".into(), true)
            .unwrap();
        let auto_seq = {
            let sent = hal.sent.lock().unwrap();
            assert_eq!(sent.len(), 1);
            assert_eq!(sent[0][4], OPCODE_SET_DEVICE_CONFIG);
            assert_eq!(&sent[0][8..12], &[0x03, 0x00, 0x25, 0x01]);
            sent[0][7]
        };
        cb.on_data(encode_mma_frame(&MmaFrame {
            frame_type: TYPE_RESP,
            opcode: OPCODE_SET_DEVICE_CONFIG,
            status: Some(0x00),
            seq: auto_seq,
            payload: vec![],
        }));

        let events = listener.events.lock().unwrap();
        assert!(events.iter().any(|e| matches!(
            e,
            FfiEngineEvent::ControlStateChanged { address, patch }
                if address == "02:00:00:44:55:66"
                    && patch.noise_control.as_ref().is_some_and(|nc| {
                        nc.mode == FfiAncMode::NoiseCancellation
                            && nc.level == Some(1)
                            && nc.active_toggles == vec!["auto_noise".to_string()]
                    })
        )));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn 电池采集_报告_开关_导出与清理_端到端() {
        use crate::types::{FfiBatteryPrecision, FfiBatterySource, FfiFormFactor};

        let dir = temp_dir("battery-e2e");
        let _ = std::fs::remove_dir_all(&dir);
        let rt = LidPopRuntime::new(
            Some(dir.to_string_lossy().into()),
            MockFfiHal::new(vec![]),
            MockListener::new(),
        )
        .unwrap();
        assert!(rt.is_battery_collection_enabled());

        let now = now_ms();
        let start = now - 30 * 60_000;
        let mk = |ts: u64, pct: u8| FfiBatterySampleInput {
            mac: "00:bb:43:aa:bb:cc".into(),
            name: "Redmi Test".into(),
            brand: "xiaomi".into(),
            model_id: Some("0x506C".into()),
            form_factor: FfiFormFactor::TwsWithCase,
            ts_ms: ts,
            source: FfiBatterySource::ControlChannel,
            precision: FfiBatteryPrecision::Exact1Pct,
            connected: true,
            battery: FfiBatteryInfo {
                left: Some(pct),
                right: Some(pct),
                case_box: Some(70),
                single: None,
                charging_left: false,
                charging_right: false,
                charging_case: false,
                charging_single: false,
            },
            audio_active: true,
            mic_active: false,
            anc_mode: Some(FfiAncMode::NoiseCancellation),
            wear: None,
        };

        assert!(rt.record_battery_sample(mk(start, 90)));
        assert!(rt.record_battery_sample(mk(start + 10 * 60_000, 87)));
        assert!(rt.record_battery_sample(mk(start + 20 * 60_000, 83)));
        assert!(rt.record_battery_sample(mk(now, 80)));

        let devs = rt.list_battery_devices();
        assert_eq!(devs.len(), 1);
        assert_eq!(devs[0].valid_session_count, 1);

        let report = rt.get_battery_report("00:bb:43:aa:bb:cc".into(), FfiBatteryTimeRange::Days7);
        assert_eq!(report.total_valid_sessions, 1);

        let csv = rt
            .export_battery_data("00:bb:43:aa:bb:cc".into(), FfiBatteryExportFormat::Csv)
            .unwrap();
        assert!(csv.contains("timestamp_utc"));

        rt.set_battery_collection_enabled(false).unwrap();
        assert!(!rt.is_battery_collection_enabled());
        assert!(!rt.record_battery_sample(mk(now + 60_000, 79)));

        rt.clear_battery_data("00:bb:43:aa:bb:cc".into()).unwrap();
        assert!(rt.list_battery_devices().is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }
}
