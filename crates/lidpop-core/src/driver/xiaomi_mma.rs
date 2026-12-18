//! 小米 / Redmi 驱动：BLE 广播解析（0xFD2D + 0x038F + 0xFF00）+ RCSP 帧 + Bluetooth E21 (SAFER+) 双向鉴权。
//!
//! 广播字段、RCSP 帧格式、双向 0x50/0x51 鉴权及 0xF2 降噪 TLV 均已在 Redmi Buds 5 Pro 实机验证。

use super::*;
use crate::model::{FormFactor, ModeCapability, NoiseControlCapability, TransportKind};
use std::time::{SystemTime, UNIX_EPOCH};

pub const XIAOMI_COMPANY_ID: u16 = 0x038F;
pub const XIAOMI_MAC_COMPANY_ID: u16 = 0xFF00;
pub const XIAOMI_VID: u16 = 0x2717;
pub const PID_REDMI_BUDS_5_PRO: u16 = 0x506C;
pub const XIAOAI_SERVICE_UUID: &str = "0000fd2d-0000-1000-8000-00805f9b34fb";

pub const MMA_HEADER: [u8; 3] = [0xFE, 0xDC, 0xBA];
pub const MMA_FOOTER: u8 = 0xEF;

/// 控制字节：bit7=1 命令 / 0 应答；bit6=1 需应答；bit0-2=targetApp (4=com.mi.earphone)
pub const TYPE_HOST_REQ: u8 = 0xC4;
pub const TYPE_RESP: u8 = 0x04;
pub const TYPE_DEV_REQ: u8 = 0xC0;
pub const TYPE_NOTIFY: u8 = 0xC7;

pub const OPCODE_REPORT_DEVICE_STATUS: u8 = 0x0E;
pub const OPCODE_AUTH_INIT: u8 = 0x50;
pub const OPCODE_AUTH_VERIFY: u8 = 0x51;
pub const OPCODE_SET_DEVICE_CONFIG: u8 = 0xF2;
pub const OPCODE_GET_DEVICE_CONFIG: u8 = 0xF3;
pub const OPCODE_NOTIFY_DEVICE_CONFIG: u8 = 0xF4;

/// CommonConfig 配置 ID：降噪模式与档位（DeviceConfigIdConstantKt.NOISE_LEVEL_CHOOSE）
pub const CONFIG_NOISE_LEVEL_CHOOSE: u16 = 11;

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

/// 从 0x038F 厂商载荷解析左/右/盒电量与主机尾号
pub fn parse_038f_payload(m: &[u8]) -> Option<(BatteryInfo, Option<[u8; 3]>)> {
    if m.len() < 11 || m[0] != 0x16 || m[1] != 0x01 || m[2] != 0x16 {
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
        b.len() >= 20 && b[0] == 0x01 && b[1] == 0x01 && b[18] == 0x17 && b[19] == 0x27
    }

    fn parse(&self, adv: &RawBlePacket) -> Option<AdvertisementInfo> {
        let b = adv.service_data_bytes("0000fd2d-")?;
        if b.len() < 20 || b[0] != 0x01 || b[1] != 0x01 || b[18] != 0x17 || b[19] != 0x27 {
            return None;
        }
        let pid = u16::from_le_bytes([b[16], b[17]]);
        let vid = u16::from_le_bytes([b[18], b[19]]);
        // 用 b[6..12] 稳定设备指纹把同一副耳机的多个 peripheral_id 聚合成一个逻辑设备
        // （实测 b[5] 会在 05/07 之间跳，不能放进指纹）
        let device_id = format!("xiaomi:{vid:04x}:{pid:04x}:{}", hex::encode(&b[6..12]));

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

        let capabilities = DeviceCapabilities {
            form_factor: FormFactor::TwsWithCase,
            has_lid_event: false,
            has_wear_detection: false,
            noise_control: Some(NoiseControlCapability {
                modes: vec![
                    ModeCapability::simple(AncMode::Off),
                    ModeCapability::simple(AncMode::NoiseCancellation),
                    ModeCapability::simple(AncMode::Transparency),
                ],
            }),
            toggles: vec![],
            control_transport: TransportKind::Rfcomm {
                service_uuid: XIAOAI_SERVICE_UUID.to_string(),
                fallback_channel: Some(24),
            },
        };

        Some(AdvertisementInfo {
            device_id,
            brand: "xiaomi".into(),
            name,
            has_explicit_name,
            model_id: Some(format!("0x{pid:04X}")),
            lid_open: None,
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
// RCSP 帧编解码与粘包拆包（严格对齐 va/f.java）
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
}

impl XiaomiMmaSession {
    pub fn new_with_seed(seed: [u8; 16]) -> Self {
        Self {
            decoder: MmaFrameDecoder::default(),
            auth: AuthState::Idle,
            seed,
            seq: 1,
        }
    }

    pub fn new_random() -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0x1122_3344_5566_7788);
        let mut seed = [0u8; 16];
        seed.copy_from_slice(&nanos.to_le_bytes());
        Self::new_with_seed(seed)
    }

    fn next_seq(&mut self) -> u8 {
        let s = self.seq;
        self.seq = self.seq.wrapping_add(1);
        s
    }

    fn parse_config_tlv(&self, data: &[u8]) -> Option<AncMode> {
        let mut i = 0;
        while i < data.len() {
            let len = data[i] as usize;
            if len == 255 {
                if i + 5 > data.len() {
                    break;
                }
                let ext_len = u16::from_be_bytes([data[i + 3], data[i + 4]]) as usize;
                i += 5 + ext_len;
                continue;
            }
            if i + 1 + len > data.len() || len < 2 {
                break;
            }
            let cfg_type = u16::from_be_bytes([data[i + 1], data[i + 2]]);
            let val = &data[i + 3..i + 1 + len];
            if cfg_type == CONFIG_NOISE_LEVEL_CHOOSE && !val.is_empty() {
                return match val[0] {
                    0x00 => Some(AncMode::Off),
                    0x01 => Some(AncMode::NoiseCancellation),
                    0x02 => Some(AncMode::Transparency),
                    _ => None,
                };
            }
            i += 1 + len;
        }
        None
    }
}

impl ControlSession for XiaomiMmaSession {
    fn on_open(&mut self) -> Vec<DriverOutput> {
        self.auth = AuthState::WaitingTargetAuthResp;
        let seq = self.next_seq();
        // AuthCheckParam: [version=1, randomFactor(16B)]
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
                // 3. 收到耳机发起的 0x51 鉴权结果：回应答，若结果为 0 则 Ready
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
                        out.push(DriverOutput::Ready);
                    } else {
                        out.push(DriverOutput::Error(DriverError::Protocol(format!(
                            "Headphone rejected peer auth: pairResult={pair_res}"
                        ))));
                    }
                }
                // 4. 设备状态上报（0x0E：电量等）与配置通知/查询（0xF3/0xF4）
                (_, true, OPCODE_REPORT_DEVICE_STATUS) => {
                    if (f.frame_type & 0x40) != 0 {
                        out.push(DriverOutput::Send(encode_mma_frame(&MmaFrame {
                            frame_type: resp_type,
                            opcode: OPCODE_REPORT_DEVICE_STATUS,
                            status: Some(0x00),
                            seq: f.seq,
                            payload: vec![],
                        })));
                    }
                    // 0x0E 载荷为 [len(1B)][type(1B)][val...]，type=0x00 为 左/右/盒 3 字节电量
                    if f.payload.len() >= 5 && f.payload[0] >= 4 && f.payload[1] == 0x00 {
                        let (left, charging_left) = decode_battery_byte(f.payload[2]);
                        let (right, charging_right) = decode_battery_byte(f.payload[3]);
                        let (case_box, charging_case) = decode_battery_byte(f.payload[4]);
                        out.push(DriverOutput::StateChanged(StatePatch {
                            battery: Some(BatteryInfo {
                                left,
                                right,
                                case_box,
                                single: None,
                                charging_left,
                                charging_right,
                                charging_case,
                                charging_single: false,
                            }),
                            ..Default::default()
                        }));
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
                    if let Some(mode) = self.parse_config_tlv(&f.payload) {
                        out.push(DriverOutput::StateChanged(StatePatch {
                            noise_control: Some(NoiseControlState {
                                mode,
                                level: None,
                                active_toggles: vec![],
                            }),
                            ..Default::default()
                        }));
                    }
                }
                (_, false, OPCODE_GET_DEVICE_CONFIG) => {
                    if let Some(mode) = self.parse_config_tlv(&f.payload) {
                        out.push(DriverOutput::StateChanged(StatePatch {
                            noise_control: Some(NoiseControlState {
                                mode,
                                level: None,
                                active_toggles: vec![],
                            }),
                            ..Default::default()
                        }));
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
                let (anc_state, anc_level) = match mode {
                    AncMode::Off => (0x00, 0x00),
                    AncMode::NoiseCancellation => (0x01, level.unwrap_or(0x02)),
                    AncMode::Transparency => (0x02, level.unwrap_or(0x00)),
                    AncMode::Adaptive => (0x01, 0x03),
                    AncMode::Custom(_) => {
                        return vec![DriverOutput::Error(DriverError::Unsupported(format!(
                            "{mode:?}"
                        )))];
                    }
                };
                let seq = self.next_seq();
                // CommonConfig TLV: [len=4, type_hi=0x00, type_lo=0x0B, anc_state, anc_level]
                let tlv = vec![
                    0x04,
                    0x00,
                    CONFIG_NOISE_LEVEL_CHOOSE as u8,
                    anc_state,
                    anc_level,
                ];
                vec![DriverOutput::Send(encode_mma_frame(&MmaFrame {
                    frame_type: TYPE_HOST_REQ,
                    opcode: OPCODE_SET_DEVICE_CONFIG,
                    status: None,
                    seq,
                    payload: tlv,
                }))]
            }
            DeviceCommand::SetToggle { key, .. } => {
                vec![DriverOutput::Error(DriverError::Unsupported(key))]
            }
            DeviceCommand::RefreshBattery => vec![],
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
    fn mma_双向四步鉴权与_0xf2_降噪编码() {
        let seed = [0x01u8; 16];
        let mut s = XiaomiMmaSession::new_with_seed(seed);

        // 1. App 发 0x50 (26 字节，含 version=1 + 16B seed)
        let open = s.on_open();
        let DriverOutput::Send(req50) = &open[0] else {
            panic!()
        };
        assert_eq!(req50.len(), 26);
        assert_eq!(req50[4], 0x50);
        assert_eq!(req50[8], 0x01);

        // 2. 耳机回 0x50 应答（计算密文） -> App 发 0x51(ver=1, res=0)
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

        // 3. 耳机发反向 0x50 挑战 -> App 回 0x50 应答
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

        // 4. 耳机发 0x51 结果(0) -> App 回 0x51 应答并 Ready
        let peer_req51 = encode_mma_frame(&MmaFrame {
            frame_type: 0xC0,
            opcode: OPCODE_AUTH_VERIFY,
            status: None,
            seq: 11,
            payload: vec![0x01, 0x00],
        });
        let step4 = s.on_bytes(&peer_req51);
        assert!(matches!(&step4[0], DriverOutput::Send(b) if b[4] == 0x51));
        assert_eq!(step4[1], DriverOutput::Ready);

        // 5. 下发降噪：0xF2 + [04 00 0B 01 02]
        let anc = s.command(DeviceCommand::SetNoiseMode {
            mode: AncMode::NoiseCancellation,
            level: None,
        });
        assert_eq!(
            anc,
            vec![DriverOutput::Send(
                hex::decode("fedcbac4f200060304000b0102ef").unwrap()
            )]
        );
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
