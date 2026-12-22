//! lidpop-cli：广播扫描、离线回放校准、状态机监控与驱动会话演示

use clap::{Parser, Subcommand};
use lidpop_core::apple::parse_apple_proximity;
use lidpop_core::ble::BleScanner;
use lidpop_core::config::{parse_mac_tail, AppConfig};
use lidpop_core::driver::apple::AppleAapSession;
use lidpop_core::driver::xiaomi_mma::{
    encode_mma_frame, xiaomi_auth_encrypt, MmaFrame, XiaomiMmaSession, OPCODE_AUTH_INIT,
    OPCODE_AUTH_VERIFY, TYPE_DEV_REQ, TYPE_RESP,
};
use lidpop_core::driver::{ControlSession, DeviceCommand, DriverOutput};
use lidpop_core::engine::ProximityEngine;
use lidpop_core::hal::{ChannelCallback, MockHal, PairedDeviceInfo, PlatformHal};
use lidpop_core::model::{
    AncMode, BatteryInfo, EngineEvent, HeadphoneState, RawBlePacket, TransportKind,
};
use std::collections::BTreeMap;
use std::fs::{File, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::path::PathBuf;
use std::time::Duration;

#[derive(Parser)]
#[command(
    name = "lidpop-cli",
    about = "LidPop 蓝牙耳机广播抓取、回放与控制验证工具"
)]
struct Cli {
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// 扫描 BLE 广播，可实时打印并录制为 JSONL
    Scan {
        /// 厂商过滤：all / apple / xiaomi，或 16 进制 Company ID（如 0x004C、038F）
        #[arg(long, default_value = "all")]
        vendor: String,
        /// 最低 RSSI（dBm），低于该值的包被丢弃
        #[arg(long, allow_hyphen_values = true)]
        min_rssi: Option<i16>,
        /// 录制文件路径（JSONL，追加写入）
        #[arg(long)]
        record: Option<PathBuf>,
        /// 扫描时长（秒），不填则运行到 Ctrl+C
        #[arg(long)]
        duration: Option<u64>,
    },
    /// 分析录制文件：按设备统计包数、RSSI、广播间隔与载荷变化
    Inspect { file: PathBuf },
    /// 实时运行近场防抖状态机，打印触发弹窗 / 状态变化 / 离场消失事件
    Watch {
        /// 配置文件路径（不存在时用默认防抖参数）
        #[arg(long)]
        config: Option<PathBuf>,
        /// 本机蓝牙 MAC 或尾 3 字节（如 02:00:00:aa:bb:cc 或 aa:bb:cc），用于识别是否已连本机
        #[arg(long)]
        host_mac: Option<String>,
        /// 运行时长（秒），不填则运行到 Ctrl+C
        #[arg(long)]
        duration: Option<u64>,
        /// 输出原始诊断包事件
        #[arg(long)]
        diagnostic: bool,
    },
    /// 用录制的 JSONL 离线回放近场防抖状态机，输出弹窗时间点与各设备统计
    Replay {
        file: PathBuf,
        #[arg(long)]
        config: Option<PathBuf>,
        #[arg(long)]
        host_mac: Option<String>,
        /// 打印每一次 DeviceUpdated
        #[arg(long)]
        verbose: bool,
    },
    /// 演示驱动层降噪指令编解码与会话状态流转（使用 MockHal）
    Anc {
        /// 厂商：apple / xiaomi
        #[arg(long)]
        vendor: String,
        /// 模式：off / anc / transparency / adaptive
        #[arg(long)]
        mode: String,
    },
}

enum VendorFilter {
    All,
    Apple,
    Xiaomi,
    CompanyId(u16),
}

impl VendorFilter {
    fn parse(s: &str) -> Result<Self, String> {
        match s.to_ascii_lowercase().as_str() {
            "all" => Ok(Self::All),
            "apple" => Ok(Self::Apple),
            "xiaomi" => Ok(Self::Xiaomi),
            other => {
                let t = other.trim_start_matches("0x");
                u16::from_str_radix(t, 16)
                    .map(Self::CompanyId)
                    .map_err(|_| format!("无法识别的厂商参数: {s}"))
            }
        }
    }

    fn matches(&self, p: &RawBlePacket) -> bool {
        match self {
            Self::All => true,
            Self::Apple => p.manufacturer_data.contains_key(&0x004C),
            Self::Xiaomi => p.has_xiaomi_hint(),
            Self::CompanyId(id) => p.manufacturer_data.contains_key(id),
        }
    }
}

fn fmt_time(ms: u64) -> String {
    let secs = ms / 1000;
    let s = (secs + 8 * 3600) % 86400;
    format!(
        "{:02}:{:02}:{:02}.{:03}",
        s / 3600,
        (s % 3600) / 60,
        s % 60,
        ms % 1000
    )
}

fn fmt_battery(b: &BatteryInfo) -> String {
    if let Some(s) = b.single {
        return format!("单={s}%{}", if b.charging_single { "(充)" } else { "" });
    }
    let one = |v: Option<u8>, ch: bool| match v {
        Some(n) => format!("{n}%{}", if ch { "(充)" } else { "" }),
        None => "-".into(),
    };
    format!(
        "左={} 右={} 盒={}",
        one(b.left, b.charging_left),
        one(b.right, b.charging_right),
        one(b.case_box, b.charging_case)
    )
}

fn load_config(
    path: Option<PathBuf>,
    host_mac: Option<String>,
    diagnostic: bool,
) -> Result<AppConfig, String> {
    let mut cfg = match path {
        Some(p) => AppConfig::load_or_default(&p).map_err(|e| e.to_string())?,
        None => AppConfig::default(),
    };
    if let Some(mac) = host_mac {
        let tail = parse_mac_tail(&mac).ok_or_else(|| format!("无法解析 MAC 地址: {mac}"))?;
        cfg.local_host_mac_tail = Some(tail);
    }
    if diagnostic {
        cfg.emit_diagnostic_packets = true;
    }
    Ok(cfg)
}

fn print_packet(p: &RawBlePacket) {
    let mfr: Vec<String> = p
        .manufacturer_data
        .iter()
        .map(|(k, v)| format!("0x{k:04X}:{v}"))
        .collect();
    let svc_data: Vec<String> = p
        .service_data
        .iter()
        .map(|(k, v)| format!("{k}:{v}"))
        .collect();
    println!(
        "[{}] [{}] RSSI={} id={} name={} mfr=[{}] svcdata=[{}] svc={}",
        fmt_time(p.timestamp_ms),
        p.event_kind,
        p.rssi.map(|r| r.to_string()).unwrap_or_else(|| "?".into()),
        p.peripheral_id,
        p.local_name.as_deref().unwrap_or("-"),
        mfr.join(","),
        svc_data.join(","),
        p.services.len()
    );
    if let Some(bytes) = p.manufacturer_bytes(0x004C) {
        if let Some(a) = parse_apple_proximity(&bytes) {
            println!(
                "    └ [Apple] {} (0x{:04X}) 配对={} status=0x{:02X} 翻转={} 左={:?} 右={:?} 盒={:?} 单={:?}(充={}) 充电位=0x{:X} lid=0x{:02X}",
                a.model.display_name(),
                a.model_raw,
                a.pairing_mode,
                a.status_byte,
                a.flipped,
                a.left_battery,
                a.right_battery,
                a.case_battery,
                a.single_battery,
                a.single_charging,
                a.charging_raw,
                a.lid_byte
            );
        }
    }
    if p.has_xiaomi_hint() {
        println!("    └ [Xiaomi 候选] 完整载荷见上方 mfr/svcdata");
    }
}

fn print_engine_event(ev: &EngineEvent, ts_ms: u64, verbose: bool) {
    match ev {
        EngineEvent::PopupTriggered { device } => {
            println!(
                "[{}] >>> 弹窗触发: {} ({}) RSSI={:?} {} 主机={:?}",
                fmt_time(ts_ms),
                device.name,
                device.id,
                device.rssi,
                fmt_battery(&device.battery),
                device.connected_host_tail.map(hex::encode)
            );
        }
        EngineEvent::PopupDismissed { device_id, reason } => {
            println!(
                "[{}] <<< 弹窗消失: {} 原因={:?}",
                fmt_time(ts_ms),
                device_id,
                reason
            );
        }
        EngineEvent::DeviceLost { device_id } => {
            println!("[{}] --- 设备离场: {}", fmt_time(ts_ms), device_id);
        }
        EngineEvent::DeviceUpdated { device } if verbose => {
            println!(
                "[{}]     更新: {} RSSI={:?} 连接={:?} {}",
                fmt_time(ts_ms),
                device.name,
                device.rssi,
                device.connection,
                fmt_battery(&device.battery)
            );
        }
        EngineEvent::DiagnosticPacket { raw } if verbose => {
            println!(
                "[{}]     [diag] {} rssi={:?}",
                fmt_time(raw.timestamp_ms),
                raw.peripheral_id,
                raw.rssi
            );
        }
        _ => {}
    }
}

#[tokio::main]
async fn main() {
    let cli = Cli::parse();
    let code = match cli.cmd {
        Cmd::Scan {
            vendor,
            min_rssi,
            record,
            duration,
        } => run_scan(vendor, min_rssi, record, duration).await,
        Cmd::Inspect { file } => run_inspect(file),
        Cmd::Watch {
            config,
            host_mac,
            duration,
            diagnostic,
        } => run_watch(config, host_mac, duration, diagnostic).await,
        Cmd::Replay {
            file,
            config,
            host_mac,
            verbose,
        } => run_replay(file, config, host_mac, verbose),
        Cmd::Anc { vendor, mode } => run_anc(vendor, mode),
    };
    if let Err(e) = code {
        eprintln!("错误: {e}");
        std::process::exit(1);
    }
}

async fn run_scan(
    vendor: String,
    min_rssi: Option<i16>,
    record: Option<PathBuf>,
    duration: Option<u64>,
) -> Result<(), String> {
    let filter = VendorFilter::parse(&vendor)?;
    let mut out: Option<File> = match &record {
        Some(path) => Some(
            OpenOptions::new()
                .create(true)
                .append(true)
                .open(path)
                .map_err(|e| format!("无法打开录制文件: {e}"))?,
        ),
        None => None,
    };

    let (mut rx, handle) = BleScanner::start_scan().await.map_err(|e| e.to_string())?;
    eprintln!("开始扫描（Ctrl+C 结束）……");

    let mut total: u64 = 0;
    let mut per_device: BTreeMap<String, u64> = BTreeMap::new();

    let deadline = async {
        match duration {
            Some(s) => tokio::time::sleep(Duration::from_secs(s)).await,
            None => std::future::pending::<()>().await,
        }
    };
    tokio::pin!(deadline);

    loop {
        tokio::select! {
            _ = &mut deadline => break,
            _ = tokio::signal::ctrl_c() => break,
            maybe = rx.recv() => {
                let Some(p) = maybe else { break };
                if !filter.matches(&p) { continue; }
                if let Some(min) = min_rssi {
                    match p.rssi {
                        Some(r) if r >= min => {}
                        _ => continue,
                    }
                }
                print_packet(&p);
                total += 1;
                *per_device.entry(p.peripheral_id.clone()).or_default() += 1;
                if let Some(f) = out.as_mut() {
                    if let Ok(line) = serde_json::to_string(&p) {
                        let _ = writeln!(f, "{line}");
                        let _ = f.flush();
                    }
                }
            }
        }
    }
    handle.stop().await;

    eprintln!(
        "\n==== 扫描结束：共 {total} 条，{} 个设备 ====",
        per_device.len()
    );
    for (id, n) in &per_device {
        eprintln!("  {id}  {n} 条");
    }
    Ok(())
}

#[derive(Default)]
struct DevStat {
    count: u64,
    rssi_min: i16,
    rssi_max: i16,
    rssi_sum: i64,
    rssi_n: u64,
    first_ts: u64,
    last_ts: u64,
    name: Option<String>,
    payload_variants: BTreeMap<u16, BTreeMap<String, u64>>,
    last_payload: BTreeMap<u16, String>,
    payload_changes: BTreeMap<u16, u64>,
}

fn run_inspect(file: PathBuf) -> Result<(), String> {
    let f = File::open(&file).map_err(|e| format!("无法打开 {}: {e}", file.display()))?;
    let mut stats: BTreeMap<String, DevStat> = BTreeMap::new();

    for line in BufReader::new(f).lines() {
        let line = line.map_err(|e| e.to_string())?;
        if line.trim().is_empty() {
            continue;
        }
        let Ok(p) = serde_json::from_str::<RawBlePacket>(&line) else {
            continue;
        };
        let s = stats
            .entry(p.peripheral_id.clone())
            .or_insert_with(|| DevStat {
                rssi_min: i16::MAX,
                rssi_max: i16::MIN,
                first_ts: p.timestamp_ms,
                ..Default::default()
            });
        s.count += 1;
        s.last_ts = p.timestamp_ms;
        if p.local_name.is_some() {
            s.name = p.local_name.clone();
        }
        if let Some(r) = p.rssi {
            s.rssi_min = s.rssi_min.min(r);
            s.rssi_max = s.rssi_max.max(r);
            s.rssi_sum += r as i64;
            s.rssi_n += 1;
        }
        for (cid, payload) in &p.manufacturer_data {
            *s.payload_variants
                .entry(*cid)
                .or_default()
                .entry(payload.clone())
                .or_default() += 1;
            if s.last_payload
                .get(cid)
                .map(|l| l != payload)
                .unwrap_or(false)
            {
                *s.payload_changes.entry(*cid).or_default() += 1;
            }
            s.last_payload.insert(*cid, payload.clone());
        }
    }

    for (id, s) in &stats {
        let span = s.last_ts.saturating_sub(s.first_ts);
        let interval = if s.count > 1 {
            span as f64 / (s.count - 1) as f64
        } else {
            0.0
        };
        println!("== {id}  name={}", s.name.as_deref().unwrap_or("-"));
        println!(
            "   总包数={}  持续={}ms  平均间隔={:.0}ms",
            s.count, span, interval
        );
        if s.rssi_n > 0 {
            println!(
                "   RSSI min/avg/max = {}/{:.1}/{}",
                s.rssi_min,
                s.rssi_sum as f64 / s.rssi_n as f64,
                s.rssi_max
            );
        }
        for (cid, variants) in &s.payload_variants {
            println!(
                "   厂商 0x{cid:04X}: 不同载荷 {} 种，变化 {} 次",
                variants.len(),
                s.payload_changes.get(cid).copied().unwrap_or(0)
            );
            if *cid == 0x004C {
                for (hexs, n) in variants {
                    if let Ok(b) = hex::decode(hexs) {
                        if let Some(a) = parse_apple_proximity(&b) {
                            println!(
                                "     {hexs} x{n} -> {} 左={:?} 右={:?} 盒={:?} 单={:?}(充={}) lid=0x{:02X}",
                                a.model.display_name(),
                                a.left_battery,
                                a.right_battery,
                                a.case_battery,
                                a.single_battery,
                                a.single_charging,
                                a.lid_byte
                            );
                        }
                    }
                }
            }
        }
    }
    Ok(())
}

async fn run_watch(
    config: Option<PathBuf>,
    host_mac: Option<String>,
    duration: Option<u64>,
    diagnostic: bool,
) -> Result<(), String> {
    let cfg = load_config(config, host_mac, diagnostic)?;
    let mut engine = ProximityEngine::with_builtins(cfg);
    let (mut rx, handle) = BleScanner::start_scan().await.map_err(|e| e.to_string())?;
    eprintln!("状态机监控中（Ctrl+C 结束）……");

    let deadline = async {
        match duration {
            Some(s) => tokio::time::sleep(Duration::from_secs(s)).await,
            None => std::future::pending::<()>().await,
        }
    };
    tokio::pin!(deadline);
    let mut ticker = tokio::time::interval(Duration::from_millis(500));

    loop {
        tokio::select! {
            _ = &mut deadline => break,
            _ = tokio::signal::ctrl_c() => break,
            _ = ticker.tick() => {
                let now_ms = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_millis() as u64)
                    .unwrap_or(0);
                for ev in engine.tick(now_ms) {
                    print_engine_event(&ev, now_ms, false);
                }
            }
            maybe = rx.recv() => {
                let Some(p) = maybe else { break };
                let ts = p.timestamp_ms;
                for ev in engine.tick(ts) {
                    print_engine_event(&ev, ts, false);
                }
                for ev in engine.handle_packet(&p) {
                    print_engine_event(&ev, ts, diagnostic);
                }
            }
        }
    }
    handle.stop().await;
    Ok(())
}

fn run_replay(
    file: PathBuf,
    config: Option<PathBuf>,
    host_mac: Option<String>,
    verbose: bool,
) -> Result<(), String> {
    let cfg = load_config(config, host_mac, false)?;
    let p_cfg = cfg.proximity.clone();
    println!(
        "回放 {}（fast={}dBm, normal={}dBm, 窗口={}包/{}ms, 冷却={}s, 离场={}s）",
        file.display(),
        p_cfg.fast_trigger_rssi_dbm,
        p_cfg.normal_trigger_rssi_dbm,
        p_cfg.confirm_window_packets,
        p_cfg.confirm_window_max_ms,
        p_cfg.cooldown_secs,
        p_cfg.absence_reset_secs
    );

    let f = File::open(&file).map_err(|e| format!("无法打开 {}: {e}", file.display()))?;
    let mut engine = ProximityEngine::with_builtins(cfg);

    let mut total_raw = 0u64;
    let mut last_ts = 0u64;
    let mut popup_count: BTreeMap<String, u64> = BTreeMap::new();
    let mut rssi_stat: BTreeMap<String, (i16, i16, i64, u64)> = BTreeMap::new();

    for line in BufReader::new(f).lines() {
        let line = line.map_err(|e| e.to_string())?;
        if line.trim().is_empty() {
            continue;
        }
        let Ok(pkt) = serde_json::from_str::<RawBlePacket>(&line) else {
            continue;
        };
        total_raw += 1;
        last_ts = pkt.timestamp_ms;

        for ev in engine.tick(pkt.timestamp_ms) {
            print_engine_event(&ev, pkt.timestamp_ms, verbose);
        }
        for ev in engine.handle_packet(&pkt) {
            match &ev {
                EngineEvent::PopupTriggered { device } => {
                    *popup_count.entry(device.id.clone()).or_default() += 1;
                }
                EngineEvent::DeviceUpdated { device } => {
                    if let Some(r) = device.rssi {
                        let entry = rssi_stat.entry(device.id.clone()).or_insert((
                            i16::MAX,
                            i16::MIN,
                            0,
                            0,
                        ));
                        entry.0 = entry.0.min(r);
                        entry.1 = entry.1.max(r);
                        entry.2 += r as i64;
                        entry.3 += 1;
                    }
                }
                _ => {}
            }
            print_engine_event(&ev, pkt.timestamp_ms, verbose);
        }
    }

    // 结尾额外推进时间，观察自动消失与离场解锁
    for step in (last_ts + 500..=last_ts + 10_000).step_by(500) {
        for ev in engine.tick(step) {
            print_engine_event(&ev, step, verbose);
        }
    }

    let devs: Vec<HeadphoneState> = engine.devices();
    println!(
        "\n==== 回放汇总：原始包 {total_raw} 条 → 识别设备 {} 台 ====",
        devs.len()
    );
    for d in devs {
        let popups = popup_count.get(&d.id).copied().unwrap_or(0);
        let rssi_desc = rssi_stat
            .get(&d.id)
            .filter(|x| x.3 > 0)
            .map(|(mn, mx, sum, n)| format!("{mn}/{:.1}/{mx}", *sum as f64 / *n as f64))
            .unwrap_or_else(|| "-".into());
        println!(
            "* {}  id={}  触发={}次  RSSI(min/avg/max)={}  {}  MAC={}  主机={}",
            d.name,
            d.id,
            popups,
            rssi_desc,
            fmt_battery(&d.battery),
            d.classic_mac.as_deref().unwrap_or("-"),
            d.connected_host_tail
                .map(hex::encode)
                .as_deref()
                .unwrap_or("-")
        );
    }
    Ok(())
}

struct NoopCb;
impl ChannelCallback for NoopCb {
    fn on_data(&self, _data: Vec<u8>) {}
    fn on_closed(&self) {}
}

fn run_anc(vendor: String, mode: String) -> Result<(), String> {
    let anc_mode = match mode.to_ascii_lowercase().as_str() {
        "off" => AncMode::Off,
        "anc" => AncMode::NoiseCancellation,
        "transparency" => AncMode::Transparency,
        "adaptive" => AncMode::Adaptive,
        other => return Err(format!("不支持的降噪模式: {other}")),
    };

    let (addr, transport, mut session, sim_replies): (
        String,
        TransportKind,
        Box<dyn ControlSession>,
        Vec<Vec<u8>>,
    ) = match vendor.to_ascii_lowercase().as_str() {
        "apple" | "beats" => (
            "02:00:00:11:22:33".into(),
            TransportKind::L2cap { psm: 0x1001 },
            Box::new(AppleAapSession::new()),
            vec![vec![0x01, 0x00, 0x04, 0x00]],
        ),
        "xiaomi" | "redmi" => {
            let seed = [0x01u8; 16];
            let mut p50 = vec![0x01];
            p50.extend_from_slice(&xiaomi_auth_encrypt(&seed));
            let resp50 = encode_mma_frame(&MmaFrame {
                frame_type: TYPE_RESP,
                opcode: OPCODE_AUTH_INIT,
                status: Some(0),
                seq: 1,
                payload: p50,
            });
            let mut c50 = vec![0x01];
            c50.extend_from_slice(&[0x55u8; 16]);
            let peer_req50 = encode_mma_frame(&MmaFrame {
                frame_type: TYPE_DEV_REQ,
                opcode: OPCODE_AUTH_INIT,
                status: None,
                seq: 10,
                payload: c50,
            });
            let peer_req51 = encode_mma_frame(&MmaFrame {
                frame_type: TYPE_DEV_REQ,
                opcode: OPCODE_AUTH_VERIFY,
                status: None,
                seq: 11,
                payload: vec![0x01, 0x00],
            });
            (
                "02:00:00:44:55:66".into(),
                TransportKind::Rfcomm {
                    service_uuid: "0000fd2d-0000-1000-8000-00805f9b34fb".into(),
                    fallback_channel: Some(24),
                },
                Box::new(XiaomiMmaSession::new_with_seed(seed)),
                vec![resp50, peer_req50, peer_req51],
            )
        }
        other => return Err(format!("未知厂商: {other}（可选 apple / xiaomi）")),
    };

    println!("注意：当前为驱动层模拟验证（MockHal）；macOS 27 真实经典蓝牙下发在 Phase 2 通过 .app 的 HalBridge 接入。");
    let hal = MockHal::with_paired(vec![PairedDeviceInfo {
        name: format!("{vendor} demo"),
        address: addr.clone(),
        connected: true,
        vendor_id: None,
        product_id: None,
        sdp_uuids: vec![],
    }]);
    let ch = hal
        .open_channel(addr, transport, Box::new(NoopCb))
        .map_err(|e| e.to_string())?;

    let dispatch = |outs: Vec<DriverOutput>| -> Result<(), String> {
        for o in outs {
            match o {
                DriverOutput::Send(bytes) => {
                    println!("  -> 发送 ({} 字节): {}", bytes.len(), hex::encode(&bytes));
                    ch.send(bytes).map_err(|e| e.to_string())?;
                }
                DriverOutput::Ready => println!("  ** 会话就绪 (Ready)"),
                DriverOutput::StateChanged(p) => println!("  ** 状态变化: {p:?}"),
                DriverOutput::Error(e) => return Err(format!("驱动报错: {e}")),
            }
        }
        Ok(())
    };

    println!("1. 打开通道，发送握手/鉴权起始包：");
    dispatch(session.on_open())?;
    for (i, reply) in sim_replies.into_iter().enumerate() {
        println!(
            "2.{} 模拟对端回包 ({} 字节): {}",
            i + 1,
            reply.len(),
            hex::encode(&reply)
        );
        dispatch(session.on_bytes(&reply))?;
    }
    println!("3. 下发降噪切换 ({anc_mode:?})：");
    dispatch(session.command(DeviceCommand::SetNoiseMode {
        mode: anc_mode,
        level: None,
    }))?;
    let _ = ch.close();
    println!("MockHal 共记录写出 {} 帧。", hal.channel.sent().len());
    Ok(())
}
