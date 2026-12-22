//! 小米 / Redmi 驱动：BLE 广播解析（0xFD2D + 0x038F + 0xFF00）+ RCSP 帧 + Bluetooth E21 (SAFER+) 双向鉴权。
//!
//! 广播字段、RCSP 帧格式、双向 0x50/0x51 鉴权及 0xF2 降噪 TLV 均已在 Redmi Buds 5 Pro 实机验证。

use super::*;
use crate::model::{
    FormFactor, LevelControlSpec, ModeCapability, NoiseControlCapability, TransportKind,
};
use std::time::{SystemTime, UNIX_EPOCH};

pub const XIAOMI_COMPANY_ID: u16 = 0x038F;
pub const XIAOMI_MAC_COMPANY_ID: u16 = 0xFF00;
pub const XIAOMI_VID: u16 = 0x2717;
pub const XIAOMI_ZIMI_VID: u16 = 0x5A4D;
pub const XIAOMI_JIELI_VID: u16 = 0x05D6;
pub const PID_REDMI_BUDS_5_PRO: u16 = 0x506C;
pub const XIAOAI_SERVICE_UUID: &str = "0000fd2d-0000-1000-8000-00805f9b34fb";
pub const XIAOAI_SPP_UUID: &str = "00001101-0000-1000-8000-008584d01810";

pub const MMA_HEADER: [u8; 3] = [0xFE, 0xDC, 0xBA];
pub const MMA_FOOTER: u8 = 0xEF;

/// 控制字节：bit7=1 命令 / 0 应答；bit6=1 需应答；bit0-2=目标端点 ID（4 表示耳机控制端）
pub const TYPE_HOST_REQ: u8 = 0xC4;
pub const TYPE_RESP: u8 = 0x04;
pub const TYPE_DEV_REQ: u8 = 0xC0;
pub const TYPE_NOTIFY: u8 = 0xC7;

pub const OPCODE_GET_DEVICE_INFO: u8 = 0x02;
pub const OPCODE_EDR_STATUS: u8 = 0x07;
pub const OPCODE_SET_DEVICE_INFO: u8 = 0x08;
pub const OPCODE_GET_RUN_INFO: u8 = 0x09;
pub const OPCODE_REPORT_STATUS: u8 = 0x0E;
pub const OPCODE_AUTH_INIT: u8 = 0x50;
pub const OPCODE_AUTH_VERIFY: u8 = 0x51;
pub const OPCODE_SET_DEVICE_CONFIG: u8 = 0xF2;
pub const OPCODE_GET_DEVICE_CONFIG: u8 = 0xF3;
pub const OPCODE_NOTIFY_DEVICE_CONFIG: u8 = 0xF4;

/// 通用配置 TLV 键（0xF2 / 0xF3 / 0xF4 载荷中的 2 字节大端 ID）
pub const CONFIG_NOISE_LEVEL: u16 = 11;
pub const CONFIG_WEAR_AND_CASE: u16 = 12;
pub const CONFIG_ADAPTIVE_NOISE: u16 = 37;
pub const CONFIG_LOW_LATENCY: u16 = 47;
pub const CONFIG_EXTENDED_DATA: u16 = 52;
pub const CONFIG_PERSONALIZED_NOISE: u16 = 59;
pub const CONFIG_EAR_CANAL_PROFILE: u16 = 62;
pub const CONFIG_SMART_NOISE: u16 = 102;
pub const CONFIG_SYNC_SWITCH: u16 = 126;

/// 隔离 4 套非通用子方言机型，防止误发标准 0xF2/0x08 指令：
/// JLS18(0xF0)、JieLi Anbei(0xF1, VID=0x2717)、OneMore Air2s(0xF1)、ZiMi 老款(0xF1)、JieLi AI2000(0xF1)
pub fn is_non_generic_dialect(vid: u16, pid: u16) -> bool {
    matches!(
        (vid, pid),
        (XIAOMI_VID, 0x34BC | 0x34BF)
            | (XIAOMI_VID, 0x501A | 0x501C | 0x5020)
            | (XIAOMI_ZIMI_VID, 0xAC01 | 0xBA02..=0xBA04 | 0xEA01..=0xEA03)
            | (XIAOMI_JIELI_VID, 0x2104)
    )
}

/// 判断是否属于小米标准通用 RCSP 协议机型（主力 0x2717 + 走标准 RCSP 的紫米芯片 L76）
pub fn is_standard_rcsp_device(vid: u16, pid: u16) -> bool {
    (vid == XIAOMI_VID && !is_non_generic_dialect(vid, pid))
        || (vid == XIAOMI_ZIMI_VID && matches!(pid, 0xEA0E..=0xEA10))
}

/// 老式自适应降噪机型白名单：
/// 仅 K73/K73a/L76/L77/L77s 使用配置 ID 11 (level=3)，其余标准 RCSP 机型统一使用独立配置 ID 37
pub fn is_legacy_adaptive_anc(pid: u16) -> bool {
    matches!(
        pid,
        0x5025 | 0x502D | 0xEA0E | 0xEA0F | 0xEA10 | 0x5034 | 0x5037 | 0x5038 | 0x505D
    )
}

/// 从 `xiaomi:{vid:04x}:{pid:04x}:...` 格式的设备指纹中解析 `(vid, pid)`
pub fn parse_xiaomi_device_id(device_id: &str) -> Option<(u16, u16)> {
    let mut parts = device_id.split(':');
    if !parts.next()?.eq_ignore_ascii_case("xiaomi") {
        return None;
    }
    let vid = u16::from_str_radix(parts.next()?, 16).ok()?;
    let pid = u16::from_str_radix(parts.next()?, 16).ok()?;
    Some((vid, pid))
}

/// 解析单个电量字节：0x7F/0xFF 表示不可用，bit7 是充电标志，低 7 位是 0..=100 百分比
pub fn decode_battery_byte(b: u8) -> (Option<u8>, bool) {
    if b == 0x7F || b == 0xFF {
        return (None, false);
    }
    let charging = (b & 0x80) != 0;
    let pct = b & 0x7F;
    if pct <= 100 {
        (Some(pct), charging)
    } else {
        (None, false)
    }
}

/// 从 0x038F 厂商载荷解析左/右/盒电量与主机尾号（标准 MIUI V2/V3 格式，m[0] ∈ {0x16, 0x17}, m[1] == 0x01）
pub fn parse_038f_payload(m: &[u8]) -> Option<(BatteryInfo, Option<[u8; 3]>)> {
    if m.len() < 11 || !matches!(m[0], 0x16 | 0x17) || m[1] != 0x01 {
        return None;
    }
    // 0x038F 是 左 / 右 / 盒，和 fd2d 相反
    let (left, charging_left) = decode_battery_byte(m[5]);
    let (right, charging_right) = decode_battery_byte(m[6]);
    let (case_box, charging_case) = decode_battery_byte(m[7]);
    let tail = Some([m[10], m[9], m[8]]);
    Some((
        BatteryInfo {
            left,
            right,
            case_box,
            single: None,
            charging_left,
            charging_right,
            charging_case,
            charging_single: false,
        },
        tail,
    ))
}

fn parse_ff00_mac(m: &[u8]) -> Option<String> {
    if m.len() < 7 || m[0] != 0x00 {
        return None;
    }
    Some(format!(
        "{:02x}:{:02x}:{:02x}:{:02x}:{:02x}:{:02x}",
        m[6], m[5], m[4], m[3], m[2], m[1]
    ))
}

pub struct XiaomiMmaDriver;

impl AdvertisementParser for XiaomiMmaDriver {
    fn matches(&self, adv: &RawBlePacket) -> bool {
        let Some(b) = adv.service_data_bytes("0000fd2d-") else {
            return false;
        };
        if b.len() < 20 || b[0] != 0x01 {
            return false;
        }
        let pid = u16::from_le_bytes([b[16], b[17]]);
        let vid = u16::from_le_bytes([b[18], b[19]]);
        vid == XIAOMI_VID || (vid == XIAOMI_ZIMI_VID && matches!(pid, 0xEA0E..=0xEA10))
    }

    fn parse(&self, adv: &RawBlePacket) -> Option<AdvertisementInfo> {
        let b = adv.service_data_bytes("0000fd2d-")?;
        if b.len() < 20 || b[0] != 0x01 {
            return None;
        }
        let pid = u16::from_le_bytes([b[16], b[17]]);
        let vid = u16::from_le_bytes([b[18], b[19]]);
        if !(vid == XIAOMI_VID || (vid == XIAOMI_ZIMI_VID && matches!(pid, 0xEA0E..=0xEA10))) {
            return None;
        }
        // 使用 5 字节设备标识（b[6..11]）作为稳定指纹，剔除 b[5]（配对状态）与 b[11]（发射功率）
        let device_id = format!("xiaomi:{vid:04x}:{pid:04x}:{}", hex::encode(&b[6..11]));

        // macOS 24B 服务数据载荷不含首 2B UUID，状态位掩码位于 b[4]
        let status_flags = b[4];
        let out_of_box = (status_flags & 0x04) != 0;
        let box_open = (status_flags & 0x02) != 0;
        // 仅在耳机在盒内（out_of_box == 0）时输出开合盖状态，戴耳离盒态给 None 防止误判
        let lid_open = if !out_of_box { Some(box_open) } else { None };

        // fd2d 实测顺序：[12]=右，[13]=左，[14]=盒
        let (right, charging_right) = decode_battery_byte(b[12]);
        let (left, charging_left) = decode_battery_byte(b[13]);
        let (case_box, charging_case) = decode_battery_byte(b[14]);

        let classic_mac = adv
            .manufacturer_bytes(XIAOMI_MAC_COMPANY_ID)
            .and_then(|m| parse_ff00_mac(&m));
        let parsed_038f = adv
            .manufacturer_bytes(XIAOMI_COMPANY_ID)
            .and_then(|m| parse_038f_payload(&m));
        let is_primary_battery_source = parsed_038f.is_some();
        let (battery, connected_host_tail) = match parsed_038f {
            Some((bat_038f, tail)) => (bat_038f, tail),
            None => (
                BatteryInfo {
                    left,
                    right,
                    case_box,
                    single: None,
                    charging_left,
                    charging_right,
                    charging_case,
                    charging_single: false,
                },
                None,
            ),
        };

        let (name, has_explicit_name) = if pid == PID_REDMI_BUDS_5_PRO {
            ("Redmi Buds 5 Pro".to_string(), false)
        } else if let Some(local) = adv
            .local_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            (local.to_string(), true)
        } else {
            (format!("Xiaomi Audio 0x{pid:04X}"), false)
        };

        // 非通用方言机型仅解析广播，绝不声明标准 RCSP 控制通道与控制能力
        let capabilities = if is_standard_rcsp_device(vid, pid) {
            DeviceCapabilities {
                form_factor: FormFactor::TwsWithCase,
                has_lid_event: true,
                has_wear_detection: true,
                noise_control: Some(NoiseControlCapability {
                    modes: vec![
                        ModeCapability::simple(AncMode::Off),
                        ModeCapability {
                            mode: AncMode::NoiseCancellation,
                            // 索引与协议 ID 11 的 ancLevel 字节一致：0=均衡, 1=轻度, 2=深度
                            level: Some(LevelControlSpec::Discrete {
                                labels: vec!["balanced".into(), "mild".into(), "deep".into()],
                            }),
                            sub_toggles: vec!["auto_noise".into()],
                        },
                        ModeCapability::simple(AncMode::Transparency),
                    ],
                }),
                toggles: vec!["ear_detection".into()],
                control_transport: TransportKind::Rfcomm {
                    service_uuid: XIAOAI_SERVICE_UUID.to_string(),
                    fallback_channel: Some(24),
                },
            }
        } else {
            DeviceCapabilities {
                form_factor: FormFactor::TwsWithCase,
                has_lid_event: true,
                has_wear_detection: false,
                noise_control: None,
                toggles: vec![],
                control_transport: TransportKind::None,
            }
        };

        Some(AdvertisementInfo {
            device_id,
            brand: "xiaomi".into(),
            name,
            has_explicit_name,
            model_id: Some(format!("0x{pid:04X}")),
            lid_open,
            lid_counter: Some(b[15]),
            battery,
            wear: None,
            capabilities,
            classic_mac,
            connected_host_tail,
            rssi: adv.rssi,
            is_primary_battery_source,
        })
    }
}

// ---------------------------------------------------------------------------
// RCSP 帧编解码与粘包拆包
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MmaFrame {
    pub frame_type: u8,
    pub opcode: u8,
    pub status: Option<u8>,
    pub seq: u8,
    pub payload: Vec<u8>,
}

pub fn is_cmd_frame(frame_type: u8) -> bool {
    (frame_type & 0x80) != 0
}

pub fn encode_mma_frame(f: &MmaFrame) -> Vec<u8> {
    // 应答帧（bit7 == 0）固定带 1 字节 status；命令帧（bit7 == 1）不带 status
    let is_resp = !is_cmd_frame(f.frame_type);
    let body_len = (if is_resp { 1 } else { 0 }) + 1 + f.payload.len();
    let mut out = Vec::with_capacity(7 + body_len + 1);
    out.extend_from_slice(&MMA_HEADER);
    out.push(f.frame_type);
    out.push(f.opcode);
    out.extend_from_slice(&(body_len as u16).to_be_bytes());
    if is_resp {
        out.push(f.status.unwrap_or(0x00));
    }
    out.push(f.seq);
    out.extend_from_slice(&f.payload);
    out.push(MMA_FOOTER);
    out
}

#[derive(Debug, Default)]
pub struct MmaFrameDecoder {
    buf: Vec<u8>,
}

impl MmaFrameDecoder {
    pub fn push(&mut self, data: &[u8]) -> Vec<MmaFrame> {
        self.buf.extend_from_slice(data);
        let mut frames = Vec::new();
        loop {
            let Some(start) = self.buf.windows(3).position(|w| w == MMA_HEADER) else {
                let keep = self.buf.len().min(2);
                let drop_n = self.buf.len() - keep;
                self.buf.drain(..drop_n);
                break;
            };
            if start > 0 {
                self.buf.drain(..start);
            }
            if self.buf.len() < 7 {
                break;
            }
            let frame_type = self.buf[3];
            let opcode = self.buf[4];
            let body_len = u16::from_be_bytes([self.buf[5], self.buf[6]]) as usize;
            if body_len == 0 || body_len > 2048 {
                self.buf.drain(..3);
                continue;
            }
            let total = 7 + body_len + 1;
            if self.buf.len() < total {
                break;
            }
            if self.buf[total - 1] != MMA_FOOTER {
                self.buf.drain(..3);
                continue;
            }
            let body = &self.buf[7..7 + body_len];
            let (status, seq, payload) = if !is_cmd_frame(frame_type) {
                if body.len() < 2 {
                    self.buf.drain(..total);
                    continue;
                }
                (Some(body[0]), body[1], body[2..].to_vec())
            } else {
                (None, body[0], body[1..].to_vec())
            };
            frames.push(MmaFrame {
                frame_type,
                opcode,
                status,
                seq,
                payload,
            });
            self.buf.drain(..total);
        }
        frames
    }
}

// ---------------------------------------------------------------------------
// Bluetooth E21 / SAFER+ Modified Ar' 加密
// ---------------------------------------------------------------------------

const fn build_exp_log() -> ([u8; 256], [u8; 256]) {
    let mut exp = [0u8; 256];
    let mut log = [0u8; 256];
    let mut v: u32 = 1;
    let mut i = 0;
    while i < 256 {
        let b = (v & 0xFF) as u8;
        exp[i] = b;
        log[b as usize] = i as u8;
        v = (v * 45) % 257;
        i += 1;
    }
    (exp, log)
}

const TABLES: ([u8; 256], [u8; 256]) = build_exp_log();

/// 标准 SAFER+ PHT：(a, b) -> (2a + b, a + b)
#[inline]
fn pht(a: &mut u8, b: &mut u8) {
    let na = a.wrapping_add(*a).wrapping_add(*b);
    let nb = a.wrapping_add(*b);
    *a = na;
    *b = nb;
}

/// SAFER+ 8 轮分组加密；`modified = true` 为 Bluetooth E1/E21 变体（第 3 轮开始前叠加明文）
pub fn safer_plus_encrypt_block_ex(input: &[u8; 16], key: &[u8; 16], modified: bool) -> [u8; 16] {
    let (exp, log) = &TABLES;

    let mut kreg = [0u8; 17];
    kreg[..16].copy_from_slice(key);
    kreg[16] = key.iter().fold(0u8, |acc, &x| acc ^ x);

    let mut subkeys = [[0u8; 16]; 17];
    subkeys[0].copy_from_slice(key);
    for r in 1..=16 {
        for b in kreg.iter_mut() {
            *b = b.rotate_left(3);
        }
        for j in 0..16 {
            let ki = kreg[(j + r) % 17];
            let bias = exp[exp[(17 * (r + 1) + (j + 1)) % 256] as usize];
            subkeys[r][j] = ki.wrapping_add(bias);
        }
    }

    let orig = *input;
    let mut x = *input;
    const ARMENIAN: [usize; 16] = [8, 11, 12, 15, 2, 1, 6, 5, 10, 9, 14, 13, 0, 7, 4, 3];
    // 0x9999 = 0b1001_1001_1001_1001：索引 0,3,4,7,8,11,12,15 走 XOR+EXP+ADD，其余走 ADD+LOG+XOR
    const XOR_MASK: u16 = 0x9999;

    for r in 0..8 {
        if modified && r == 2 {
            for i in 0..16 {
                x[i] = if (XOR_MASK & (1 << i)) != 0 {
                    x[i] ^ orig[i]
                } else {
                    x[i].wrapping_add(orig[i])
                };
            }
        }
        let ka = &subkeys[2 * r];
        let kb = &subkeys[2 * r + 1];
        for i in 0..16 {
            if (XOR_MASK & (1 << i)) != 0 {
                x[i] = exp[(x[i] ^ ka[i]) as usize].wrapping_add(kb[i]);
            } else {
                x[i] = log[x[i].wrapping_add(ka[i]) as usize] ^ kb[i];
            }
        }
        for layer in 0..4 {
            let mut i = 0;
            while i < 16 {
                let (mut a, mut b) = (x[i], x[i + 1]);
                pht(&mut a, &mut b);
                x[i] = a;
                x[i + 1] = b;
                i += 2;
            }
            if layer < 3 {
                let prev = x;
                for (dst, &src_idx) in ARMENIAN.iter().enumerate() {
                    x[dst] = prev[src_idx];
                }
            }
        }
    }

    let kf = &subkeys[16];
    for i in 0..16 {
        x[i] = if (XOR_MASK & (1 << i)) != 0 {
            x[i] ^ kf[i]
        } else {
            x[i].wrapping_add(kf[i])
        };
    }
    x
}

pub fn safer_plus_encrypt_block(input: &[u8; 16], key: &[u8; 16]) -> [u8; 16] {
    safer_plus_encrypt_block_ex(input, key, false)
}

/// Bluetooth E21 挑战加密（SAFER+ Modified Ar' 变体）：
/// 明文固定为 `11 22 33 33 22 11 ...`，密钥为随机挑战且末字节异或 `0x06`
pub fn xiaomi_auth_encrypt(random16: &[u8; 16]) -> [u8; 16] {
    const PLAIN: [u8; 16] = [
        0x11, 0x22, 0x33, 0x33, 0x22, 0x11, 0x11, 0x22, 0x33, 0x33, 0x22, 0x11, 0x11, 0x22, 0x33,
        0x33,
    ];
    let mut key = *random16;
    key[15] ^= 0x06;
    safer_plus_encrypt_block_ex(&PLAIN, &key, true)
}

// ---------------------------------------------------------------------------
// XiaomiMmaSession 控制会话（双向 0x50/0x51 鉴权 + 0xF2/0xF3/0xF4 降噪配置）
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum AuthState {
    Idle,
    WaitingTargetAuthResp,
    WaitingPeerChallenge,
    WaitingPeerResult,
    Ready,
}

pub struct XiaomiMmaSession {
    decoder: MmaFrameDecoder,
    auth: AuthState,
    seed: [u8; 16],
    seq: u8,
    vid: Option<u16>,
    pid: Option<u16>,
    current_anc_state: Option<u8>,
    current_anc_level: Option<u8>,
    auto_noise_enabled: bool,
    pending_auto_noise_ack: Option<(u8, bool)>,
    ear_detection_enabled: Option<bool>,
}

fn parse_hex_model_id(model_id: Option<&str>) -> Option<u16> {
    let raw = model_id?.trim();
    let hex = raw
        .strip_prefix("0x")
        .or_else(|| raw.strip_prefix("0X"))
        .unwrap_or(raw);
    u16::from_str_radix(hex, 16).ok()
}

fn decode_mul_battery(data: &[u8]) -> Option<BatteryInfo> {
    if data.len() < 3 {
        return None;
    }
    let (left, charging_left) = decode_battery_byte(data[0]);
    let (right, charging_right) = decode_battery_byte(data[1]);
    let (case_box, charging_case) = decode_battery_byte(data[2]);
    Some(BatteryInfo {
        left,
        right,
        case_box,
        single: None,
        charging_left,
        charging_right,
        charging_case,
        charging_single: false,
    })
}

fn decode_anc_state_byte(b: u8) -> Option<AncMode> {
    match b {
        0x00 => Some(AncMode::Off),
        0x01 => Some(AncMode::NoiseCancellation),
        0x02 => Some(AncMode::Transparency),
        _ => None,
    }
}

fn merge_patch(dst: &mut Option<StatePatch>, part: StatePatch) {
    let target = dst.get_or_insert_with(StatePatch::default);
    if part.battery.is_some() {
        target.battery = part.battery;
    }
    if part.noise_control.is_some() {
        target.noise_control = part.noise_control;
    }
    if part.wear.is_some() {
        target.wear = part.wear;
    }
    if part.toggles.is_some() {
        target.toggles = part.toggles;
    }
}

impl XiaomiMmaSession {
    pub fn new_with_seed_and_model(seed: [u8; 16], model_id: Option<&str>) -> Self {
        Self {
            decoder: MmaFrameDecoder::default(),
            auth: AuthState::Idle,
            seed,
            seq: 1,
            vid: None,
            pid: parse_hex_model_id(model_id),
            current_anc_state: None,
            current_anc_level: None,
            auto_noise_enabled: false,
            pending_auto_noise_ack: None,
            ear_detection_enabled: None,
        }
    }

    pub fn new_with_seed(seed: [u8; 16]) -> Self {
        Self::new_with_seed_and_model(seed, None)
    }

    pub fn new_random_with_model(model_id: Option<&str>) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0x1122_3344_5566_7788);
        let mut seed = [0u8; 16];
        seed.copy_from_slice(&nanos.to_le_bytes());
        Self::new_with_seed_and_model(seed, model_id)
    }

    pub fn new_random() -> Self {
        Self::new_random_with_model(None)
    }

    fn is_legacy_adaptive(&self) -> bool {
        self.pid.is_some_and(is_legacy_adaptive_anc)
    }

    fn next_seq(&mut self) -> u8 {
        let s = self.seq;
        self.seq = self.seq.wrapping_add(1);
        s
    }

    fn build_host_req_with_seq(&mut self, opcode: u8, payload: Vec<u8>) -> (u8, Vec<u8>) {
        let seq = self.next_seq();
        let frame = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_HOST_REQ,
            opcode,
            status: None,
            seq,
            payload,
        });
        (seq, frame)
    }

    fn build_host_req(&mut self, opcode: u8, payload: Vec<u8>) -> Vec<u8> {
        self.build_host_req_with_seq(opcode, payload).1
    }

    fn build_noise_state(&self, state_byte: u8, level: Option<u8>) -> Option<NoiseControlState> {
        // 顶层模式严格只有关闭 / 降噪 / 通透；自适应属于降噪模式下的档位/子开关
        let mode = decode_anc_state_byte(state_byte)?;
        let is_auto = state_byte == 0x01
            && ((self.is_legacy_adaptive() && level == Some(0x03))
                || (!self.is_legacy_adaptive() && self.auto_noise_enabled));
        let active_toggles = if is_auto {
            vec!["auto_noise".into()]
        } else {
            vec![]
        };
        Some(NoiseControlState {
            mode,
            level,
            active_toggles,
        })
    }

    /// 连接鉴权就绪后主动同步：0x02 基础信息/电量/VID-PID、0xF3 ID 11/12/37、0x09 运行态
    fn build_initial_sync_frames(&mut self) -> Vec<DriverOutput> {
        let get_device_info = self.build_host_req(OPCODE_GET_DEVICE_INFO, vec![0xFF; 4]);
        let get_config = self.build_host_req(
            OPCODE_GET_DEVICE_CONFIG,
            vec![0x00, 0x0B, 0x00, 0x0C, 0x00, 0x25],
        );
        let get_run_info = self.build_host_req(OPCODE_GET_RUN_INFO, vec![0xFF; 4]);
        vec![
            DriverOutput::Send(get_device_info),
            DriverOutput::Send(get_config),
            DriverOutput::Send(get_run_info),
        ]
    }

    /// 解析佩戴检测开关字节（仅接受 0x00=开启、0x01=关闭，忽略 0xFF 等无效哨兵值）
    fn apply_ear_detection_byte(&mut self, val: u8, patch: &mut Option<StatePatch>) {
        let enabled = match val {
            0x00 => true,
            0x01 => false,
            _ => return,
        };
        self.ear_detection_enabled = Some(enabled);
        merge_patch(
            patch,
            StatePatch {
                toggles: Some(vec![FeatureToggle {
                    key: "ear_detection".into(),
                    label: "Ear Detection".into(),
                    enabled,
                }]),
                ..Default::default()
            },
        );
    }

    /// 解析 2 字节键通用配置 TLV 数组（0xF3 应答 / 0xF4 通知），处理 ID 11/12/37/126
    fn parse_config_tlv_patch(&mut self, data: &[u8]) -> Option<StatePatch> {
        let mut i = 0;
        let mut patch: Option<StatePatch> = None;
        let mut seen_id11 = false;
        let mut seen_id37 = false;
        while i < data.len() {
            let len = data[i] as usize;
            if len == 255 {
                if i + 5 > data.len() {
                    break;
                }
                let ext_type = u16::from_be_bytes([data[i + 1], data[i + 2]]);
                // 仅扩展键 52 走 5 + ext_len 扩展分支；遇到其他扩展键立即终止，防止死循环
                if ext_type != CONFIG_EXTENDED_DATA {
                    break;
                }
                let ext_len = u16::from_be_bytes([data[i + 3], data[i + 4]]) as usize;
                let step = 5 + ext_len;
                if i + step > data.len() {
                    break;
                }
                i += step;
                continue;
            }
            if i + 1 + len > data.len() || len < 2 {
                break;
            }
            let cfg_type = u16::from_be_bytes([data[i + 1], data[i + 2]]);
            let val = &data[i + 3..i + 1 + len];
            match cfg_type {
                CONFIG_NOISE_LEVEL if !val.is_empty() => {
                    self.current_anc_state = Some(val[0]);
                    self.current_anc_level = val.get(1).copied();
                    seen_id11 = true;
                }
                CONFIG_WEAR_AND_CASE if !val.is_empty() => {
                    // 在盒与入耳标志位（只读解析）：bit3 左入耳、bit2 右入耳、bit1 左在盒、bit0 右在盒
                    let flags = val[0];
                    merge_patch(
                        &mut patch,
                        StatePatch {
                            wear: Some(WearState {
                                left_in_ear: Some((flags & 0x08) != 0),
                                right_in_ear: Some((flags & 0x04) != 0),
                            }),
                            ..Default::default()
                        },
                    );
                }
                CONFIG_ADAPTIVE_NOISE if !val.is_empty() => {
                    self.auto_noise_enabled = val[0] == 0x01;
                    seen_id37 = true;
                }
                CONFIG_SYNC_SWITCH if val.len() >= 2 && val[0] == 0x00 => {
                    // 同步开关配置：subCmd=0 为佩戴检测开关（0x00=开, 0x01=关），subCmd=1 为热词开关
                    self.apply_ear_detection_byte(val[1], &mut patch);
                }
                _ => {}
            }
            i += 1 + len;
        }
        // 等整帧 TLV 扫完再合成降噪模式，避免同帧内 ID 11 排在 ID 37 前面时漏掉自适应态
        if seen_id11 || seen_id37 {
            if let Some(state_byte) = self.current_anc_state {
                let should_emit =
                    seen_id11 || (seen_id37 && state_byte == 0x01 && !self.is_legacy_adaptive());
                if should_emit {
                    if let Some(nc) = self.build_noise_state(state_byte, self.current_anc_level) {
                        merge_patch(
                            &mut patch,
                            StatePatch {
                                noise_control: Some(nc),
                                ..Default::default()
                            },
                        );
                    }
                }
            }
        }
        patch
    }

    /// 解析 0x02（设备目标信息）1 字节 type 的 TLV 列表
    fn parse_target_info_patch(&mut self, data: &[u8]) -> Option<StatePatch> {
        let mut i = 0;
        let mut patch: Option<StatePatch> = None;
        while i + 2 <= data.len() {
            let len = data[i] as usize;
            if len == 0 || i + 1 + len > data.len() {
                break;
            }
            let attr_type = data[i + 1];
            let val = &data[i + 2..i + 1 + len];
            match attr_type {
                0x02 if val.len() == 1 => {
                    let (single, charging_single) = decode_battery_byte(val[0]);
                    if single.is_some() {
                        merge_patch(
                            &mut patch,
                            StatePatch {
                                battery: Some(BatteryInfo {
                                    single,
                                    charging_single,
                                    ..Default::default()
                                }),
                                ..Default::default()
                            },
                        );
                    }
                }
                0x03 if val.len() == 4 => {
                    self.vid = Some(u16::from_be_bytes([val[0], val[1]]));
                    self.pid = Some(u16::from_be_bytes([val[2], val[3]]));
                }
                0x07 if val.len() >= 3 => {
                    if let Some(bat) = decode_mul_battery(val) {
                        merge_patch(
                            &mut patch,
                            StatePatch {
                                battery: Some(bat),
                                ..Default::default()
                            },
                        );
                    }
                }
                _ => {}
            }
            i += 1 + len;
        }
        patch
    }

    /// 解析 0x09（设备运行态信息）1 字节 type 的 TLV 列表（含 type=5 嵌套子 TLV）
    fn parse_run_info_patch(&mut self, data: &[u8]) -> Option<StatePatch> {
        let mut i = 0;
        let mut patch: Option<StatePatch> = None;
        while i + 2 <= data.len() {
            let len = data[i] as usize;
            if len == 0 || i + 1 + len > data.len() {
                break;
            }
            let attr_type = data[i + 1];
            let val = &data[i + 2..i + 1 + len];
            match attr_type {
                0x05 => {
                    let mut j = 0;
                    while j + 2 <= val.len() {
                        let sub_len = val[j] as usize;
                        if sub_len == 0 || j + 1 + sub_len > val.len() {
                            break;
                        }
                        let sub_type = val[j + 1];
                        let sub_val = &val[j + 2..j + 1 + sub_len];
                        if sub_type == 0x06 && !sub_val.is_empty() {
                            // 兼容 0x09 type=5 嵌套子项 type=6（字节语义：0x00=开启，0x01=关闭）
                            self.apply_ear_detection_byte(sub_val[0], &mut patch);
                        }
                        j += 1 + sub_len;
                    }
                }
                0x09 if !val.is_empty() && self.current_anc_state.is_none() => {
                    self.current_anc_state = Some(val[0]);
                    if let Some(nc) = self.build_noise_state(val[0], self.current_anc_level) {
                        merge_patch(
                            &mut patch,
                            StatePatch {
                                noise_control: Some(nc),
                                ..Default::default()
                            },
                        );
                    }
                }
                0x0A if !val.is_empty() => {
                    // 0x09 外层 type=0x0A 为佩戴检测开关主读源（0x00=开, 0x01=关）
                    self.apply_ear_detection_byte(val[0], &mut patch);
                }
                _ => {}
            }
            i += 1 + len;
        }
        patch
    }

    /// 循环解析 0x0E（设备状态主动上报）多 TLV 流
    fn parse_status_report_patch(&mut self, data: &[u8]) -> Option<StatePatch> {
        let mut i = 0;
        let mut patch: Option<StatePatch> = None;
        while i + 2 <= data.len() {
            let len = data[i] as usize;
            if len == 0 || i + 1 + len > data.len() {
                break;
            }
            let attr_type = data[i + 1];
            let val = &data[i + 2..i + 1 + len];
            match attr_type {
                0x00 if val.len() >= 3 => {
                    if let Some(bat) = decode_mul_battery(val) {
                        merge_patch(
                            &mut patch,
                            StatePatch {
                                battery: Some(bat),
                                ..Default::default()
                            },
                        );
                    }
                }
                0x04 if !val.is_empty() => {
                    self.current_anc_state = Some(val[0]);
                    if let Some(nc) = self.build_noise_state(val[0], self.current_anc_level) {
                        merge_patch(
                            &mut patch,
                            StatePatch {
                                noise_control: Some(nc),
                                ..Default::default()
                            },
                        );
                    }
                }
                _ => {}
            }
            i += 1 + len;
        }
        patch
    }
}

impl ControlSession for XiaomiMmaSession {
    fn on_open(&mut self) -> Vec<DriverOutput> {
        self.auth = AuthState::WaitingTargetAuthResp;
        let seq = self.next_seq();
        // 鉴权挑战载荷：[version=1, random_challenge(16B)]
        let mut payload = Vec::with_capacity(17);
        payload.push(0x01);
        payload.extend_from_slice(&self.seed);
        let frame = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_HOST_REQ,
            opcode: OPCODE_AUTH_INIT,
            status: None,
            seq,
            payload,
        });
        vec![DriverOutput::Send(frame)]
    }

    fn on_bytes(&mut self, data: &[u8]) -> Vec<DriverOutput> {
        let frames = self.decoder.push(data);
        let mut out = Vec::new();
        for f in frames {
            let is_cmd = is_cmd_frame(f.frame_type);
            let resp_type = f.frame_type & 0x07;
            match (self.auth, is_cmd, f.opcode) {
                // 1. 收到耳机对我们 0x50 挑战的应答：比对密文并发送 0x51(ver=1, pairResult)
                (AuthState::WaitingTargetAuthResp, false, OPCODE_AUTH_INIT) => {
                    let expected = xiaomi_auth_encrypt(&self.seed);
                    let ok = f.payload.len() >= 17 && f.payload[1..17] == expected;
                    let pair_result = if ok { 0x00 } else { 0x01 };
                    self.auth = AuthState::WaitingPeerChallenge;
                    let seq = self.next_seq();
                    out.push(DriverOutput::Send(encode_mma_frame(&MmaFrame {
                        frame_type: TYPE_HOST_REQ,
                        opcode: OPCODE_AUTH_VERIFY,
                        status: None,
                        seq,
                        payload: vec![0x01, pair_result],
                    })));
                    if !ok {
                        out.push(DriverOutput::Error(DriverError::Protocol(
                            "Headphone 0x50 auth cipher mismatch".into(),
                        )));
                    }
                }
                // 2. 收到耳机发起的反向 0x50 挑战：计算加密应答回传
                (
                    AuthState::WaitingPeerChallenge | AuthState::WaitingTargetAuthResp,
                    true,
                    OPCODE_AUTH_INIT,
                ) => {
                    if f.payload.len() < 17 {
                        out.push(DriverOutput::Error(DriverError::Protocol(
                            "Headphone 0x50 challenge payload too short".into(),
                        )));
                        continue;
                    }
                    let mut dev_rand = [0u8; 16];
                    dev_rand.copy_from_slice(&f.payload[1..17]);
                    let cipher = xiaomi_auth_encrypt(&dev_rand);
                    let mut payload = Vec::with_capacity(17);
                    payload.push(0x01);
                    payload.extend_from_slice(&cipher);
                    self.auth = AuthState::WaitingPeerResult;
                    out.push(DriverOutput::Send(encode_mma_frame(&MmaFrame {
                        frame_type: resp_type,
                        opcode: OPCODE_AUTH_INIT,
                        status: Some(0x00),
                        seq: f.seq,
                        payload,
                    })));
                }
                // 3. 收到耳机发起的 0x51 鉴权结果：回应答，若结果为 0 则下发初始同步并 Ready
                (_, true, OPCODE_AUTH_VERIFY) => {
                    let pair_res = f.payload.get(1).copied().unwrap_or(0xFF);
                    out.push(DriverOutput::Send(encode_mma_frame(&MmaFrame {
                        frame_type: resp_type,
                        opcode: OPCODE_AUTH_VERIFY,
                        status: Some(0x00),
                        seq: f.seq,
                        payload: vec![0x01],
                    })));
                    if pair_res == 0x00 {
                        self.auth = AuthState::Ready;
                        out.extend(self.build_initial_sync_frames());
                        out.push(DriverOutput::Ready);
                    } else {
                        out.push(DriverOutput::Error(DriverError::Protocol(format!(
                            "Headphone rejected peer auth: pairResult={pair_res}"
                        ))));
                    }
                }
                // 4. 设备信息与运行态查询应答（0x02 / 0x09）
                (_, false, OPCODE_GET_DEVICE_INFO) => {
                    if f.status == Some(0x00) {
                        if let Some(patch) = self.parse_target_info_patch(&f.payload) {
                            out.push(DriverOutput::StateChanged(patch));
                        }
                    }
                }
                (_, false, OPCODE_GET_RUN_INFO) => {
                    if f.status == Some(0x00) {
                        if let Some(patch) = self.parse_run_info_patch(&f.payload) {
                            out.push(DriverOutput::StateChanged(patch));
                        }
                    }
                }
                // 5. EDR 状态上报（0x07，仅回 ACK 避免耳机重传）、设备状态上报（0x0E：多 TLV 流）与配置通知/查询（0xF3/0xF4）
                (_, true, OPCODE_EDR_STATUS) => {
                    if (f.frame_type & 0x40) != 0 {
                        out.push(DriverOutput::Send(encode_mma_frame(&MmaFrame {
                            frame_type: resp_type,
                            opcode: OPCODE_EDR_STATUS,
                            status: Some(0x00),
                            seq: f.seq,
                            payload: vec![],
                        })));
                    }
                }
                (_, true, OPCODE_REPORT_STATUS) => {
                    if (f.frame_type & 0x40) != 0 {
                        out.push(DriverOutput::Send(encode_mma_frame(&MmaFrame {
                            frame_type: resp_type,
                            opcode: OPCODE_REPORT_STATUS,
                            status: Some(0x00),
                            seq: f.seq,
                            payload: vec![],
                        })));
                    }
                    if let Some(patch) = self.parse_status_report_patch(&f.payload) {
                        out.push(DriverOutput::StateChanged(patch));
                    }
                }
                (_, true, OPCODE_NOTIFY_DEVICE_CONFIG) => {
                    if (f.frame_type & 0x40) != 0 {
                        out.push(DriverOutput::Send(encode_mma_frame(&MmaFrame {
                            frame_type: resp_type,
                            opcode: OPCODE_NOTIFY_DEVICE_CONFIG,
                            status: Some(0x00),
                            seq: f.seq,
                            payload: vec![],
                        })));
                    }
                    if let Some(patch) = self.parse_config_tlv_patch(&f.payload) {
                        out.push(DriverOutput::StateChanged(patch));
                    }
                }
                (_, false, OPCODE_GET_DEVICE_CONFIG) => {
                    if f.status == Some(0x00) {
                        if let Some(patch) = self.parse_config_tlv_patch(&f.payload) {
                            out.push(DriverOutput::StateChanged(patch));
                        }
                    }
                }
                // 6. 检查设置指令的应答状态码（0 为成功），ID 37 应答成功后立即同步本地状态并回查二次确认
                (_, false, OPCODE_SET_DEVICE_CONFIG | OPCODE_SET_DEVICE_INFO) => {
                    if f.opcode == OPCODE_SET_DEVICE_CONFIG
                        && self
                            .pending_auto_noise_ack
                            .is_some_and(|(seq, _)| seq == f.seq)
                    {
                        let (_, target_enabled) = self.pending_auto_noise_ack.take().unwrap();
                        if f.status == Some(0x00) {
                            // 耳机侧不会主动推送 0xF4 ID 37，收到成功 ACK 后立刻更新并回查确认
                            self.auto_noise_enabled = target_enabled;
                            if self.current_anc_state == Some(0x01) {
                                if let Some(nc) =
                                    self.build_noise_state(0x01, self.current_anc_level)
                                {
                                    out.push(DriverOutput::StateChanged(StatePatch {
                                        noise_control: Some(nc),
                                        ..Default::default()
                                    }));
                                }
                            }
                            let query = self.build_host_req(
                                OPCODE_GET_DEVICE_CONFIG,
                                vec![0x00, CONFIG_ADAPTIVE_NOISE as u8],
                            );
                            out.push(DriverOutput::Send(query));
                        }
                    }
                    if let Some(st) = f.status.filter(|&s| s != 0x00) {
                        out.push(DriverOutput::Error(DriverError::Protocol(format!(
                            "Set command 0x{:02X} failed with status={st}",
                            f.opcode
                        ))));
                    }
                }
                _ => {}
            }
        }
        out
    }

    fn command(&mut self, cmd: DeviceCommand) -> Vec<DriverOutput> {
        match cmd {
            DeviceCommand::SetNoiseMode { mode, level } => {
                if self.auth != AuthState::Ready {
                    return vec![DriverOutput::Error(DriverError::NotReady)];
                }
                let mut out = Vec::new();
                match mode {
                    AncMode::Off => {
                        let frame =
                            self.build_host_req(OPCODE_SET_DEVICE_INFO, vec![0x02, 0x04, 0x00]);
                        out.push(DriverOutput::Send(frame));
                    }
                    AncMode::NoiseCancellation => {
                        if let Some(lvl) = level {
                            // 手动指定档位时，新代机型若处于自适应态需先显式关闭 ID 37
                            if !self.is_legacy_adaptive() && self.auto_noise_enabled {
                                let (seq, off_auto) = self.build_host_req_with_seq(
                                    OPCODE_SET_DEVICE_CONFIG,
                                    vec![0x03, 0x00, CONFIG_ADAPTIVE_NOISE as u8, 0x00],
                                );
                                self.pending_auto_noise_ack = Some((seq, false));
                                out.push(DriverOutput::Send(off_auto));
                            }
                            let frame = self.build_host_req(
                                OPCODE_SET_DEVICE_CONFIG,
                                vec![0x04, 0x00, CONFIG_NOISE_LEVEL as u8, 0x01, lvl],
                            );
                            out.push(DriverOutput::Send(frame));
                        } else {
                            // 仅切换主模式时只发 0x08，完整保留用户原有的自适应或手动档位偏好
                            let frame =
                                self.build_host_req(OPCODE_SET_DEVICE_INFO, vec![0x02, 0x04, 0x01]);
                            out.push(DriverOutput::Send(frame));
                        }
                    }
                    AncMode::Transparency => {
                        if let Some(lvl) = level {
                            let frame = self.build_host_req(
                                OPCODE_SET_DEVICE_CONFIG,
                                vec![0x04, 0x00, CONFIG_NOISE_LEVEL as u8, 0x02, lvl],
                            );
                            out.push(DriverOutput::Send(frame));
                        } else {
                            let frame =
                                self.build_host_req(OPCODE_SET_DEVICE_INFO, vec![0x02, 0x04, 0x02]);
                            out.push(DriverOutput::Send(frame));
                        }
                    }
                    AncMode::Adaptive | AncMode::Custom(_) => {
                        // 自适应在小米耳机上是降噪模式下的档位/子开关，统一走 SetToggle("auto_noise", ..)
                        return vec![DriverOutput::Error(DriverError::Unsupported(format!(
                            "{mode:?}"
                        )))];
                    }
                }
                out
            }
            DeviceCommand::SetToggle { key, enabled } => {
                if self.auth != AuthState::Ready {
                    return vec![DriverOutput::Error(DriverError::NotReady)];
                }
                match key.as_str() {
                    "ear_detection" => {
                        // 注意字节语义取反：0x00=开启，0x01=关闭
                        let val = if enabled { 0x00 } else { 0x01 };
                        let frame =
                            self.build_host_req(OPCODE_SET_DEVICE_INFO, vec![0x02, 0x06, val]);
                        vec![DriverOutput::Send(frame)]
                    }
                    "auto_noise" => {
                        if self.is_legacy_adaptive() {
                            // 老机型（K73/K73a/L76/L77/L77s）走 ID 11 (1, 3)；关闭时恢复原手动档位或默认深度(2)
                            let lvl = if enabled {
                                0x03
                            } else {
                                self.current_anc_level
                                    .filter(|&l| l != 0x03)
                                    .unwrap_or(0x02)
                            };
                            let frame = self.build_host_req(
                                OPCODE_SET_DEVICE_CONFIG,
                                vec![0x04, 0x00, CONFIG_NOISE_LEVEL as u8, 0x01, lvl],
                            );
                            vec![DriverOutput::Send(frame)]
                        } else {
                            let mut out = Vec::new();
                            // 开启自适应时若当前不在降噪态，先切入降噪模式再写 ID 37
                            if enabled && self.current_anc_state != Some(0x01) {
                                let enter_anc = self
                                    .build_host_req(OPCODE_SET_DEVICE_INFO, vec![0x02, 0x04, 0x01]);
                                out.push(DriverOutput::Send(enter_anc));
                            }
                            let (seq, frame) = self.build_host_req_with_seq(
                                OPCODE_SET_DEVICE_CONFIG,
                                vec![0x03, 0x00, CONFIG_ADAPTIVE_NOISE as u8, u8::from(enabled)],
                            );
                            self.pending_auto_noise_ack = Some((seq, enabled));
                            out.push(DriverOutput::Send(frame));
                            out
                        }
                    }
                    "smart_denoise" => {
                        let frame = self.build_host_req(
                            OPCODE_SET_DEVICE_CONFIG,
                            vec![0x03, 0x00, CONFIG_SMART_NOISE as u8, u8::from(enabled)],
                        );
                        vec![DriverOutput::Send(frame)]
                    }
                    "low_latency" => {
                        let frame = self.build_host_req(
                            OPCODE_SET_DEVICE_CONFIG,
                            vec![0x03, 0x00, CONFIG_LOW_LATENCY as u8, u8::from(enabled)],
                        );
                        vec![DriverOutput::Send(frame)]
                    }
                    _ => vec![DriverOutput::Error(DriverError::Unsupported(key))],
                }
            }
            DeviceCommand::RefreshBattery => {
                if self.auth != AuthState::Ready {
                    return vec![];
                }
                vec![DriverOutput::Send(
                    self.build_host_req(OPCODE_GET_DEVICE_INFO, vec![0xFF; 4]),
                )]
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn redmi_pkt(id: &str, fd2d: &str, mfr_id: Option<(u16, &str)>) -> RawBlePacket {
        RawBlePacket {
            timestamp_ms: 0,
            event_kind: "service_data".into(),
            peripheral_id: id.into(),
            local_name: None,
            rssi: Some(-55),
            tx_power: None,
            manufacturer_data: mfr_id
                .into_iter()
                .map(|(k, v)| (k, v.to_string()))
                .collect(),
            service_data: [(XIAOAI_SERVICE_UUID.to_string(), fd2d.to_string())]
                .into_iter()
                .collect(),
            services: vec![],
        }
    }

    #[test]
    fn redmi_真机_左右耳反序与拿左耳变化() {
        let p_both = redmi_pkt(
            "fe31c422",
            "01010600b105d4adf2057400d0da64066c5017277f800100",
            Some((0xFF00, "00665544000002")),
        );
        let info = XiaomiMmaDriver.parse(&p_both).unwrap();
        assert_eq!(info.name, "Redmi Buds 5 Pro");
        assert_eq!(info.battery.left, Some(90));
        assert_eq!(info.battery.right, Some(80));
        assert_eq!(info.battery.case_box, Some(100));
        assert_eq!(info.classic_mac.as_deref(), Some("02:00:00:44:55:66"));

        let p_left_out = redmi_pkt(
            "bbb873a5",
            "01010600b105d4adf2057400d05a64066c5017277f800100",
            Some((0x038F, "1601164d4e5ad064ccbbaa00000264817cfa000002665544")),
        );
        let info2 = XiaomiMmaDriver.parse(&p_left_out).unwrap();
        assert!(!info2.battery.charging_left);
        assert_eq!(info2.connected_host_tail, Some([0xaa, 0xbb, 0xcc]));
        assert_eq!(info.device_id, info2.device_id);
    }

    #[test]
    fn 交叉核对_038f_反序电量() {
        let (bat, tail) = parse_038f_payload(
            &hex::decode("1601164d4edad064ccbbaa00000264817cfa000002665544").unwrap(),
        )
        .unwrap();
        assert_eq!(bat.left, Some(90));
        assert_eq!(bat.right, Some(80));
        assert_eq!(bat.case_box, Some(100));
        assert_eq!(tail, Some([0xaa, 0xbb, 0xcc]));
    }

    #[test]
    fn mma_粘包半帧与脏字节重同步() {
        let f1 = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_RESP,
            opcode: 0x50,
            status: Some(0x00),
            seq: 1,
            payload: vec![0xAA, 0xBB],
        });
        let f2 = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_NOTIFY,
            opcode: OPCODE_NOTIFY_DEVICE_CONFIG,
            status: None,
            seq: 2,
            payload: vec![0x04, 0x00, 0x0B, 0x01, 0x02],
        });
        let mut stream = vec![0x12, 0xFE, 0xDC, 0x99];
        stream.extend_from_slice(&f1);
        stream.extend_from_slice(&f2);

        let mut dec = MmaFrameDecoder::default();
        let mid = stream.len() / 2;
        let mut got = dec.push(&stream[..mid]);
        got.extend(dec.push(&stream[mid..]));
        assert_eq!(got.len(), 2);
        assert_eq!(got[0].opcode, 0x50);
        assert_eq!(got[0].status, Some(0x00));
        assert_eq!(got[1].opcode, OPCODE_NOTIFY_DEVICE_CONFIG);
        assert_eq!(got[1].payload, vec![0x04, 0x00, 0x0B, 0x01, 0x02]);
    }

    #[test]
    fn xiaomi_e21_加密确定性() {
        let r1 = [0x01u8; 16];
        let c1 = xiaomi_auth_encrypt(&r1);
        let c2 = xiaomi_auth_encrypt(&r1);
        assert_eq!(c1, c2);
        assert_ne!(c1, r1);
    }

    #[test]
    fn mma_双向四步鉴权与_0x08_降噪及初始同步() {
        let seed = [0x01u8; 16];
        let mut s = XiaomiMmaSession::new_with_seed_and_model(seed, Some("0x506C"));

        // 1. 主机端发 0x50 (26 字节，含 version=1 + 16B seed)
        let open = s.on_open();
        let DriverOutput::Send(req50) = &open[0] else {
            panic!()
        };
        assert_eq!(req50.len(), 26);
        assert_eq!(req50[4], 0x50);
        assert_eq!(req50[8], 0x01);

        // 2. 耳机回 0x50 应答（计算密文） -> 主机端发 0x51(ver=1, res=0)
        let mut p50 = vec![0x01];
        p50.extend_from_slice(&xiaomi_auth_encrypt(&seed));
        let resp50 = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_RESP,
            opcode: OPCODE_AUTH_INIT,
            status: Some(0x00),
            seq: 1,
            payload: p50,
        });
        let step2 = s.on_bytes(&resp50);
        assert!(
            matches!(&step2[0], DriverOutput::Send(b) if b[4] == 0x51 && b[8] == 0x01 && b[9] == 0x00)
        );

        // 3. 耳机发反向 0x50 挑战 -> 主机端回 0x50 应答
        let dev_rand = [0x55u8; 16];
        let mut c50 = vec![0x01];
        c50.extend_from_slice(&dev_rand);
        let peer_req50 = encode_mma_frame(&MmaFrame {
            frame_type: 0xC0,
            opcode: OPCODE_AUTH_INIT,
            status: None,
            seq: 10,
            payload: c50,
        });
        let step3 = s.on_bytes(&peer_req50);
        assert!(
            matches!(&step3[0], DriverOutput::Send(b) if b[3] == 0x00 && b[4] == 0x50 && b[7] == 0x00)
        );

        // 4. 耳机发 0x51 结果(0) -> 回 ACK + 发初始同步三连(0x02/0xF3/0x09) + Ready
        let peer_req51 = encode_mma_frame(&MmaFrame {
            frame_type: 0xC0,
            opcode: OPCODE_AUTH_VERIFY,
            status: None,
            seq: 11,
            payload: vec![0x01, 0x00],
        });
        let step4 = s.on_bytes(&peer_req51);
        assert_eq!(step4.len(), 5);
        assert!(matches!(&step4[0], DriverOutput::Send(b) if b[4] == 0x51));
        assert!(matches!(&step4[1], DriverOutput::Send(b) if b[4] == OPCODE_GET_DEVICE_INFO));
        assert!(
            matches!(&step4[2], DriverOutput::Send(b) if b[4] == OPCODE_GET_DEVICE_CONFIG && b[8..14] == [0x00, 0x0B, 0x00, 0x0C, 0x00, 0x25])
        );
        assert!(matches!(&step4[3], DriverOutput::Send(b) if b[4] == OPCODE_GET_RUN_INFO));
        assert_eq!(step4[4], DriverOutput::Ready);

        // 5. 仅切主模式走 0x08（不覆盖档位）
        let anc = s.command(DeviceCommand::SetNoiseMode {
            mode: AncMode::NoiseCancellation,
            level: None,
        });
        assert_eq!(
            anc,
            vec![DriverOutput::Send(
                hex::decode("fedcbac408000406020401ef").unwrap()
            )]
        );

        // 6. 指定档位时走 0xF2 ID 11
        let anc_mild = s.command(DeviceCommand::SetNoiseMode {
            mode: AncMode::NoiseCancellation,
            level: Some(0x01),
        });
        assert_eq!(
            anc_mild,
            vec![DriverOutput::Send(
                hex::decode("fedcbac4f200060704000b0101ef").unwrap()
            )]
        );

        // 7. 顶层 SetNoiseMode(Adaptive) 不再支持，需走降噪子开关 auto_noise
        let unsupported = s.command(DeviceCommand::SetNoiseMode {
            mode: AncMode::Adaptive,
            level: None,
        });
        assert!(matches!(
            unsupported.as_slice(),
            [DriverOutput::Error(DriverError::Unsupported(_))]
        ));

        // 8. 新代机型(N76)开启 auto_noise 先切入降噪再发 0xF2 ID 37=1；收到 ACK 后立刻同步并回查 0xF3 [00 25]
        let adaptive_on = s.command(DeviceCommand::SetToggle {
            key: "auto_noise".into(),
            enabled: true,
        });
        assert_eq!(
            adaptive_on,
            vec![
                DriverOutput::Send(hex::decode("fedcbac408000408020401ef").unwrap()),
                DriverOutput::Send(hex::decode("fedcbac4f200050903002501ef").unwrap()),
            ]
        );
        // 模拟耳机先回 0xF4 ID 11 (1, 0) 再回 0xF2 seq=9 status=0
        let _ = s.on_bytes(&encode_mma_frame(&MmaFrame {
            frame_type: TYPE_NOTIFY,
            opcode: OPCODE_NOTIFY_DEVICE_CONFIG,
            status: None,
            seq: 3,
            payload: vec![0x04, 0x00, 0x0B, 0x01, 0x00],
        }));
        let ack_auto_on = s.on_bytes(&encode_mma_frame(&MmaFrame {
            frame_type: TYPE_RESP,
            opcode: OPCODE_SET_DEVICE_CONFIG,
            status: Some(0x00),
            seq: 9,
            payload: vec![],
        }));
        assert_eq!(ack_auto_on.len(), 2);
        match &ack_auto_on[0] {
            DriverOutput::StateChanged(p) => {
                let nc = p.noise_control.as_ref().unwrap();
                assert_eq!(nc.mode, AncMode::NoiseCancellation);
                assert_eq!(nc.level, Some(0x00));
                assert_eq!(nc.active_toggles, vec!["auto_noise".to_string()]);
            }
            o => panic!("意外输出: {o:?}"),
        }
        assert!(matches!(
            &ack_auto_on[1],
            DriverOutput::Send(q) if q == &hex::decode("fedcbac4f300030a0025ef").unwrap()
        ));

        // 9. 自适应开启期间仅切顶层降噪模式（level: None）只发 0x08，绝不关闭 ID 37
        let keep_auto = s.command(DeviceCommand::SetNoiseMode {
            mode: AncMode::NoiseCancellation,
            level: None,
        });
        assert_eq!(
            keep_auto,
            vec![DriverOutput::Send(
                hex::decode("fedcbac40800040b020401ef").unwrap()
            )]
        );

        // 10. 指定手动档位（level: Some(1)）时先关闭 ID 37 再写 ID 11 (1, 1)，收到 ACK 后清空 active_toggles
        let manual_mild = s.command(DeviceCommand::SetNoiseMode {
            mode: AncMode::NoiseCancellation,
            level: Some(0x01),
        });
        assert_eq!(
            manual_mild,
            vec![
                DriverOutput::Send(hex::decode("fedcbac4f200050c03002500ef").unwrap()),
                DriverOutput::Send(hex::decode("fedcbac4f200060d04000b0101ef").unwrap()),
            ]
        );
        let ack_auto_off = s.on_bytes(&encode_mma_frame(&MmaFrame {
            frame_type: TYPE_RESP,
            opcode: OPCODE_SET_DEVICE_CONFIG,
            status: Some(0x00),
            seq: 12,
            payload: vec![],
        }));
        match &ack_auto_off[0] {
            DriverOutput::StateChanged(p) => {
                let nc = p.noise_control.as_ref().unwrap();
                assert_eq!(nc.mode, AncMode::NoiseCancellation);
                assert!(nc.active_toggles.is_empty());
            }
            o => panic!("意外输出: {o:?}"),
        }

        // 11. 佩戴检测开关字节语义取反：true -> 0x00，false -> 0x01
        assert_eq!(
            s.command(DeviceCommand::SetToggle {
                key: "ear_detection".into(),
                enabled: true,
            }),
            vec![DriverOutput::Send(
                hex::decode("fedcbac40800040f020600ef").unwrap()
            )]
        );
        assert_eq!(
            s.command(DeviceCommand::SetToggle {
                key: "ear_detection".into(),
                enabled: false,
            }),
            vec![DriverOutput::Send(
                hex::decode("fedcbac408000410020601ef").unwrap()
            )]
        );

        // 12. 老机型(L76/K73 等) auto_noise 兼容 ID 11 (1, 3)，回报态也保持 NoiseCancellation + active_toggles
        let mut legacy = XiaomiMmaSession::new_with_seed_and_model(seed, Some("0x5025"));
        legacy.auth = AuthState::Ready;
        assert_eq!(
            legacy.command(DeviceCommand::SetToggle {
                key: "auto_noise".into(),
                enabled: true,
            }),
            vec![DriverOutput::Send(
                hex::decode("fedcbac4f200060104000b0103ef").unwrap()
            )]
        );
        let legacy_notify = legacy.on_bytes(&encode_mma_frame(&MmaFrame {
            frame_type: TYPE_NOTIFY,
            opcode: OPCODE_NOTIFY_DEVICE_CONFIG,
            status: None,
            seq: 5,
            payload: vec![0x04, 0x00, 0x0B, 0x01, 0x03],
        }));
        match &legacy_notify[1] {
            DriverOutput::StateChanged(p) => {
                let nc = p.noise_control.as_ref().unwrap();
                assert_eq!(nc.mode, AncMode::NoiseCancellation);
                assert_eq!(nc.level, Some(0x03));
                assert_eq!(nc.active_toggles, vec!["auto_noise".to_string()]);
            }
            o => panic!("意外输出: {o:?}"),
        }
    }

    #[test]
    fn 广播_b4_开合盖_出盒门禁_l76与非通用方言隔离() {
        // N76 在盒合盖 (b[4]=0x90) -> lid_open=Some(false)
        let closed = redmi_pkt(
            "p1",
            "010106009005a1b2c3d4e5f6d0ff64056c5017277f800100",
            None,
        );
        let c_info = XiaomiMmaDriver.parse(&closed).unwrap();
        assert!(c_info.capabilities.has_lid_event);
        assert_eq!(c_info.lid_open, Some(false));
        // 指纹只取 5 字节设备标识，不含 b[11]（发射功率）
        assert_eq!(c_info.device_id, "xiaomi:2717:506c:a1b2c3d4e5");

        // N76 在盒开盖 (b[4]=0xbb) -> lid_open=Some(true)
        let open = redmi_pkt(
            "p2",
            "01010600bb07a1b2c3d4e5f6d0da64066c50172777800100",
            None,
        );
        assert_eq!(XiaomiMmaDriver.parse(&open).unwrap().lid_open, Some(true));

        // P79A 戴耳离盒 (b[4]=0xbf, outBox=1, boxOpen=1) -> lid_open=None，且 0x038F m[2]=0x39 可正常作主源
        let p79a = redmi_pkt(
            "p3",
            "01015700bf07a1b2c3d4e5f65550ff4bee5017270e000000",
            Some((0x038F, "1601394d6e5055ff0ef38f1300d65e23d34b1300d65e23d3")),
        );
        let p79a_info = XiaomiMmaDriver.parse(&p79a).unwrap();
        assert_eq!(p79a_info.lid_open, None);
        assert!(p79a_info.is_primary_battery_source);
        assert_eq!(p79a_info.battery.left, Some(80));
        assert_eq!(p79a_info.battery.right, Some(85));

        // majorId != 1 (b[1]=0x03) 的 N74A 也能匹配
        let n74a = redmi_pkt(
            "p4",
            "01031900b205a1b2c3d4e5f6555064017f50172700000000",
            None,
        );
        assert!(XiaomiMmaDriver.matches(&n74a));

        // L76 (VID=0x5A4D, PID=0xEA0E) 走标准 RCSP
        let l76 = redmi_pkt(
            "p5",
            "01010600b205a1b2c3d4e5f6555064010eea4d5a00000000",
            None,
        );
        let l76_info = XiaomiMmaDriver.parse(&l76).unwrap();
        assert!(matches!(
            l76_info.capabilities.control_transport,
            TransportKind::Rfcomm { .. }
        ));

        // JLS18 (VID=0x2717, PID=0x34BC) 仅解析广播，绝不宣告标准 RCSP 控制通道
        let jls18 = redmi_pkt(
            "p6",
            "01010600b205a1b2c3d4e5f655506401bc34172700000000",
            None,
        );
        let jls18_info = XiaomiMmaDriver.parse(&jls18).unwrap();
        assert_eq!(
            jls18_info.capabilities.control_transport,
            TransportKind::None
        );
        assert!(jls18_info.capabilities.noise_control.is_none());

        // JieLi Anbei (VID=0x2717, PID=0x34BF) 同样必须隔离，绝不能当成标准 RCSP 机型
        assert!(is_non_generic_dialect(XIAOMI_VID, 0x34BF));
        assert!(!is_standard_rcsp_device(XIAOMI_VID, 0x34BF));
        let anbei = redmi_pkt(
            "p7",
            "01010600b205a1b2c3d4e5f655506401bf34172700000000",
            None,
        );
        let anbei_info = XiaomiMmaDriver.parse(&anbei).unwrap();
        assert_eq!(
            anbei_info.capabilities.control_transport,
            TransportKind::None
        );
        assert!(anbei_info.capabilities.noise_control.is_none());
    }

    #[test]
    fn 解析_0x0e_多tlv_0x02_0x09_及_f3_id11_12_37() {
        let mut s = XiaomiMmaSession::new_with_seed_and_model([0x01; 16], Some("0x506C"));
        s.auth = AuthState::Ready;

        // 0x0E 前置 type=1 角色状态，后面才是 type=0 电量与 type=4 降噪状态
        let multi_0e = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_DEV_REQ,
            opcode: OPCODE_REPORT_STATUS,
            status: None,
            seq: 20,
            payload: vec![
                0x02, 0x01, 0x01, 0x04, 0x00, 0x55, 0x5A, 0x64, 0x02, 0x04, 0x02,
            ],
        });
        let outs_0e = s.on_bytes(&multi_0e);
        assert!(
            matches!(&outs_0e[0], DriverOutput::Send(ack) if ack == &hex::decode("fedcba000e00020014ef").unwrap())
        );
        match &outs_0e[1] {
            DriverOutput::StateChanged(p) => {
                assert_eq!(p.battery.as_ref().unwrap().left, Some(85));
                assert_eq!(p.battery.as_ref().unwrap().right, Some(90));
                assert_eq!(
                    p.noise_control.as_ref().unwrap().mode,
                    AncMode::Transparency
                );
            }
            o => panic!("意外输出: {o:?}"),
        }

        // 0xF3 同时返回 ID 11(ancState=1, level=2)、ID 12(左入耳=1, 右入耳=0, 在盒=0)、ID 37(auto=1)
        let f3 = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_RESP,
            opcode: OPCODE_GET_DEVICE_CONFIG,
            status: Some(0x00),
            seq: 21,
            payload: vec![
                0x04, 0x00, 0x0B, 0x01, 0x02, 0x03, 0x00, 0x0C, 0x08, 0x03, 0x00, 0x25, 0x01,
            ],
        });
        let outs_f3 = s.on_bytes(&f3);
        match &outs_f3[0] {
            DriverOutput::StateChanged(p) => {
                let nc = p.noise_control.as_ref().unwrap();
                assert_eq!(nc.mode, AncMode::NoiseCancellation);
                assert_eq!(nc.level, Some(0x02));
                assert_eq!(nc.active_toggles, vec!["auto_noise".to_string()]);
                let w = p.wear.as_ref().unwrap();
                assert_eq!(w.left_in_ear, Some(true));
                assert_eq!(w.right_in_ear, Some(false));
            }
            o => panic!("意外输出: {o:?}"),
        }

        // 0x07（EDR 状态上报）必须回复空 payload ACK，防止耳机重传
        let edr_frame = hex::decode("fedcbac00700020401ef").unwrap();
        let outs_07 = s.on_bytes(&edr_frame);
        assert_eq!(
            outs_07,
            vec![DriverOutput::Send(
                hex::decode("fedcba000700020004ef").unwrap()
            )]
        );

        // 0x09 外层 type=5 嵌套子项 type=6，val=0x00 表示佩戴检测开启
        let run_info = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_RESP,
            opcode: OPCODE_GET_RUN_INFO,
            status: Some(0x00),
            seq: 22,
            payload: vec![0x04, 0x05, 0x02, 0x06, 0x00],
        });
        let outs_run = s.on_bytes(&run_info);
        match &outs_run[0] {
            DriverOutput::StateChanged(p) => {
                let t = &p.toggles.as_ref().unwrap()[0];
                assert_eq!(t.key, "ear_detection");
                assert!(t.enabled);
            }
            o => panic!("意外输出: {o:?}"),
        }

        // 0x09 外层 type=0x0A 佩戴检测开关主读源：0x00=开, 0x01=关, 0xFF=无效忽略
        let run_wear_on = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_RESP,
            opcode: OPCODE_GET_RUN_INFO,
            status: Some(0x00),
            seq: 24,
            payload: vec![0x02, 0x0A, 0x00],
        });
        match &s.on_bytes(&run_wear_on)[0] {
            DriverOutput::StateChanged(p) => {
                let t = &p.toggles.as_ref().unwrap()[0];
                assert_eq!(t.key, "ear_detection");
                assert!(t.enabled);
            }
            o => panic!("意外输出: {o:?}"),
        }
        let run_wear_off = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_RESP,
            opcode: OPCODE_GET_RUN_INFO,
            status: Some(0x00),
            seq: 25,
            payload: vec![0x02, 0x0A, 0x01],
        });
        match &s.on_bytes(&run_wear_off)[0] {
            DriverOutput::StateChanged(p) => {
                let t = &p.toggles.as_ref().unwrap()[0];
                assert_eq!(t.key, "ear_detection");
                assert!(!t.enabled);
            }
            o => panic!("意外输出: {o:?}"),
        }
        let run_wear_invalid = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_RESP,
            opcode: OPCODE_GET_RUN_INFO,
            status: Some(0x00),
            seq: 26,
            payload: vec![0x02, 0x0A, 0xFF],
        });
        assert!(s.on_bytes(&run_wear_invalid).is_empty());

        // 0xF4 配置 ID 126 (0x007E)：subCmd=0 为佩戴检测，subCmd=1 热词不应触发
        let f4_wear_off = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_NOTIFY,
            opcode: OPCODE_NOTIFY_DEVICE_CONFIG,
            status: None,
            seq: 27,
            payload: vec![0x04, 0x00, 0x7E, 0x00, 0x01],
        });
        match &s.on_bytes(&f4_wear_off)[1] {
            DriverOutput::StateChanged(p) => {
                let t = &p.toggles.as_ref().unwrap()[0];
                assert_eq!(t.key, "ear_detection");
                assert!(!t.enabled);
            }
            o => panic!("意外输出: {o:?}"),
        }
        let f4_wear_on = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_NOTIFY,
            opcode: OPCODE_NOTIFY_DEVICE_CONFIG,
            status: None,
            seq: 28,
            payload: vec![0x04, 0x00, 0x7E, 0x00, 0x00],
        });
        match &s.on_bytes(&f4_wear_on)[1] {
            DriverOutput::StateChanged(p) => {
                let t = &p.toggles.as_ref().unwrap()[0];
                assert_eq!(t.key, "ear_detection");
                assert!(t.enabled);
            }
            o => panic!("意外输出: {o:?}"),
        }
        let f4_hotword = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_NOTIFY,
            opcode: OPCODE_NOTIFY_DEVICE_CONFIG,
            status: None,
            seq: 29,
            payload: vec![0x04, 0x00, 0x7E, 0x01, 0x01],
        });
        let outs_hotword = s.on_bytes(&f4_hotword);
        assert_eq!(outs_hotword.len(), 1);
        assert!(matches!(&outs_hotword[0], DriverOutput::Send(_)));

        // 0x02 返回 type=3 (VID/PID) 与 type=7 (三段电量)
        let target_info = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_RESP,
            opcode: OPCODE_GET_DEVICE_INFO,
            status: Some(0x00),
            seq: 23,
            payload: vec![
                0x05, 0x03, 0x27, 0x17, 0x50, 0x25, 0x04, 0x07, 0x46, 0x4B, 0x50,
            ],
        });
        let outs_ti = s.on_bytes(&target_info);
        match &outs_ti[0] {
            DriverOutput::StateChanged(p) => {
                assert_eq!(p.battery.as_ref().unwrap().left, Some(70));
            }
            o => panic!("意外输出: {o:?}"),
        }
        // 已更新为老机型 0x5025，auto_noise 应切回 ID 11 (1, 3)
        assert!(matches!(
            s.command(DeviceCommand::SetToggle {
                key: "auto_noise".into(),
                enabled: true,
            })[0],
            DriverOutput::Send(ref b) if b[4] == OPCODE_SET_DEVICE_CONFIG && b[8..13] == [0x04, 0x00, 0x0B, 0x01, 0x03]
        ));
    }

    #[test]
    fn 通用配置tlv_扩展长度52跳过与非法扩展键安全终止() {
        let mut s = XiaomiMmaSession::new_with_seed_and_model([0x01; 16], Some("0x506C"));
        s.auth = AuthState::Ready;

        // len=0xFF 且扩展键为 52 (0x0034) 时跳过 5 + ext_len 字节，继续解析后续 ID 11 与 ID 12
        let ext52_frame = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_RESP,
            opcode: OPCODE_GET_DEVICE_CONFIG,
            status: Some(0x00),
            seq: 30,
            payload: vec![
                0xFF, 0x00, 0x34, 0x00, 0x03, 0xAA, 0xBB, 0xCC, 0x04, 0x00, 0x0B, 0x02, 0x01, 0x03,
                0x00, 0x0C, 0x04,
            ],
        });
        let outs = s.on_bytes(&ext52_frame);
        assert_eq!(outs.len(), 1);
        match &outs[0] {
            DriverOutput::StateChanged(p) => {
                let nc = p.noise_control.as_ref().unwrap();
                assert_eq!(nc.mode, AncMode::Transparency);
                assert_eq!(nc.level, Some(0x01));
                let w = p.wear.as_ref().unwrap();
                assert_eq!(w.left_in_ear, Some(false));
                assert_eq!(w.right_in_ear, Some(true));
            }
            o => panic!("意外输出: {o:?}"),
        }

        // len=0xFF 且扩展键非 52（例如 0x000B）时必须立刻终止循环，避免死循环并保留前置已解析补丁
        let bad_ext_frame = encode_mma_frame(&MmaFrame {
            frame_type: TYPE_RESP,
            opcode: OPCODE_GET_DEVICE_CONFIG,
            status: Some(0x00),
            seq: 31,
            payload: vec![
                0x03, 0x00, 0x0C, 0x08, 0xFF, 0x00, 0x0B, 0x00, 0x01, 0x00, 0x04, 0x00, 0x0B, 0x00,
                0x00,
            ],
        });
        let outs_bad = s.on_bytes(&bad_ext_frame);
        assert_eq!(outs_bad.len(), 1);
        match &outs_bad[0] {
            DriverOutput::StateChanged(p) => {
                let w = p.wear.as_ref().unwrap();
                assert_eq!(w.left_in_ear, Some(true));
                assert_eq!(w.right_in_ear, Some(false));
                assert!(p.noise_control.is_none());
            }
            o => panic!("意外输出: {o:?}"),
        }
    }

    #[test]
    fn 真实_0x0e_电量和_0xf4_通知解析并回_ack() {
        let mut s = XiaomiMmaSession::new_with_seed([0x01; 16]);
        let bat_frame = hex::decode("fedcbac70e0006190400dada5fef").unwrap();
        let outs = s.on_bytes(&bat_frame);
        assert!(
            matches!(&outs[0], DriverOutput::Send(ack) if ack == &hex::decode("fedcba070e00020019ef").unwrap())
        );
        match &outs[1] {
            DriverOutput::StateChanged(p) => {
                let b = p.battery.as_ref().unwrap();
                assert_eq!(b.left, Some(90));
                assert!(b.charging_left);
                assert_eq!(b.right, Some(90));
                assert!(b.charging_right);
                assert_eq!(b.case_box, Some(95));
                assert!(!b.charging_case);
            }
            o => panic!("意外输出: {o:?}"),
        }

        let anc_frame = hex::decode("fedcbac7f400060404000b0200ef").unwrap();
        let outs2 = s.on_bytes(&anc_frame);
        assert!(
            matches!(&outs2[0], DriverOutput::Send(ack) if ack == &hex::decode("fedcba07f400020004ef").unwrap())
        );
        match &outs2[1] {
            DriverOutput::StateChanged(p) => {
                assert_eq!(
                    p.noise_control.as_ref().unwrap().mode,
                    AncMode::Transparency
                );
            }
            o => panic!("意外输出: {o:?}"),
        }
    }
}
