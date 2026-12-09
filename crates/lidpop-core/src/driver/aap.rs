//! Apple Accessory Protocol (AAP / AACP) 纯协议编解码（Sans-I/O，L2CAP PSM 0x1001）。
//!
//! 帧格式参考开源社区公开的互操作协议资料（librepods / librepods-rs / AAP-Protocol-Defintion）：
//! - 通用控制/通知帧头：`04 00 04 00 <opcode:2B LE> <payload...>`
//! - 握手包：`00 00 04 00 01 00 02 00 ...`（16 字节），对端回 `01 00 04 00 ...`

use crate::model::{AncMode, BatteryInfo, WearState};

/// AAP 经典蓝牙 L2CAP PSM
pub const AAP_PSM: u16 = 0x1001;

/// 通用 AAP 帧头
pub const AAP_HEADER: [u8; 4] = [0x04, 0x00, 0x04, 0x00];

/// 连接建立后发送的握手包
pub const AAP_HANDSHAKE: [u8; 16] = [
    0x00, 0x00, 0x04, 0x00, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
];

/// 握手应答帧前缀
pub const AAP_HANDSHAKE_ACK_PREFIX: [u8; 4] = [0x01, 0x00, 0x04, 0x00];

/// 开启扩展特性（含自适应、对话感知等）
pub const AAP_SET_FEATURE_FLAGS: [u8; 14] = [
    0x04, 0x00, 0x04, 0x00, 0x4D, 0x00, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
];

/// 订阅全部状态通知（电量、入耳、降噪、对话感知等）
pub const AAP_REQUEST_NOTIFICATIONS: [u8; 10] = [
    0x04, 0x00, 0x04, 0x00, 0x0F, 0x00, 0xFF, 0xFF, 0xFF, 0xFF,
];

pub const OPCODE_BATTERY: u16 = 0x0004;
pub const OPCODE_EAR_DETECTION: u16 = 0x0006;
pub const OPCODE_CONTROL_COMMAND: u16 = 0x0009;
pub const OPCODE_REQUEST_NOTIFICATIONS: u16 = 0x000F;
pub const OPCODE_SET_FEATURE_FLAGS: u16 = 0x004D;

pub const CTRL_EAR_DETECTION_CONFIG: u8 = 0x0A;
pub const CTRL_LISTENING_MODE: u8 = 0x0D;
pub const CTRL_CONVERSATION_AWARENESS: u8 = 0x28;

/// 将统一降噪模式编码为 AAP 字节
pub fn anc_mode_byte(mode: &AncMode) -> Option<u8> {
    match mode {
        AncMode::Off => Some(0x01),
        AncMode::NoiseCancellation => Some(0x02),
        AncMode::Transparency => Some(0x03),
        AncMode::Adaptive => Some(0x04),
        AncMode::Custom(_) => None,
    }
}

/// 将 AAP 字节解码为统一降噪模式
pub fn anc_mode_from_byte(b: u8) -> Option<AncMode> {
    match b {
        0x01 => Some(AncMode::Off),
        0x02 => Some(AncMode::NoiseCancellation),
        0x03 => Some(AncMode::Transparency),
        0x04 => Some(AncMode::Adaptive),
        _ => None,
    }
}

/// 编码 11 字节控制指令：`04 00 04 00 09 00 <cmd_id> <v1> <v2> <v3> <v4>`
pub fn encode_control_command(cmd_id: u8, v1: u8, v2: u8, v3: u8, v4: u8) -> Vec<u8> {
    let mut frame = Vec::with_capacity(11);
    frame.extend_from_slice(&AAP_HEADER);
    frame.extend_from_slice(&OPCODE_CONTROL_COMMAND.to_le_bytes());
    frame.extend_from_slice(&[cmd_id, v1, v2, v3, v4]);
    frame
}

/// 编码切换聆听模式指令
pub fn encode_listening_mode(mode: &AncMode) -> Option<Vec<u8>> {
    anc_mode_byte(mode).map(|b| encode_control_command(CTRL_LISTENING_MODE, b, 0x00, 0x00, 0x00))
}

/// 编码开关对话感知指令
pub fn encode_conversation_awareness(enabled: bool) -> Vec<u8> {
    let flag = if enabled { 0x01 } else { 0x02 };
    encode_control_command(CTRL_CONVERSATION_AWARENESS, flag, 0x00, 0x00, 0x00)
}

/// 编码开关入耳检测指令
pub fn encode_ear_detection_config(enabled: bool) -> Vec<u8> {
    let flag = if enabled { 0x01 } else { 0x02 };
    encode_control_command(CTRL_EAR_DETECTION_CONFIG, flag, 0x00, 0x00, 0x00)
}

/// AAP 流式解码事件
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AapEvent {
    HandshakeAck,
    Battery(BatteryInfo),
    EarDetection(WearState),
    ListeningMode(AncMode),
    ConversationAwareness(bool),
}

/// 解析入耳检测单路字节：0x00=入耳，0x01=离耳，0x02=在盒
fn decode_ear_byte(b: u8) -> Option<bool> {
    match b {
        0x00 => Some(true),
        0x01 | 0x02 => Some(false),
        _ => None,
    }
}

/// 从缓冲区尝试解码下一帧 AAP 消息。
///
/// 返回 `Some(event)` 表示成功消费一帧；返回 `None` 表示缓冲区已清空或尾部为半帧，需等待更多字节。
pub fn decode_next_frame(buf: &mut Vec<u8>) -> Option<AapEvent> {
    loop {
        if buf.is_empty() {
            return None;
        }

        // 1. 握手应答（消费 4 字节前缀，后续未知尾字节由重同步循环安全跳过）
        if buf.starts_with(&AAP_HANDSHAKE_ACK_PREFIX) {
            buf.drain(..AAP_HANDSHAKE_ACK_PREFIX.len());
            return Some(AapEvent::HandshakeAck);
        }

        // 2. 标准控制/通知帧：04 00 04 00 <opcode:2B LE> ...
        if buf.starts_with(&AAP_HEADER) {
            if buf.len() < 6 {
                return None; // 半帧，等 opcode
            }
            let opcode = u16::from_le_bytes([buf[4], buf[5]]);
            match opcode {
                OPCODE_BATTERY => {
                    if buf.len() < 7 {
                        return None;
                    }
                    let count = buf[6] as usize;
                    let total_len = 7 + count * 5;
                    if buf.len() < total_len {
                        return None; // 半帧
                    }
                    let mut bat = BatteryInfo::default();
                    for i in 0..count {
                        let base = 7 + i * 5;
                        let comp_type = buf[base];
                        let level = buf[base + 2];
                        let status = buf[base + 3];
                        // status == 0x04 表示离线/在盒断开；电量 > 100 无效
                        let valid_level = (status != 0x04 && level <= 100).then_some(level);
                        let charging = status == 0x01 && valid_level.is_some();
                        match comp_type {
                            0x01 => {
                                bat.single = valid_level;
                                bat.charging_single = charging;
                            }
                            0x02 => {
                                bat.right = valid_level;
                                bat.charging_right = charging;
                            }
                            0x04 => {
                                bat.left = valid_level;
                                bat.charging_left = charging;
                            }
                            0x08 => {
                                bat.case_box = valid_level;
                                bat.charging_case = charging;
                            }
                            _ => {}
                        }
                    }
                    buf.drain(..total_len);
                    return Some(AapEvent::Battery(bat));
                }
                OPCODE_EAR_DETECTION => {
                    if buf.len() < 8 {
                        return None;
                    }
                    let primary = decode_ear_byte(buf[6]);
                    let secondary = decode_ear_byte(buf[7]);
                    buf.drain(..8);
                    return Some(AapEvent::EarDetection(WearState {
                        left_in_ear: primary,
                        right_in_ear: secondary,
                    }));
                }
                OPCODE_CONTROL_COMMAND => {
                    if buf.len() < 11 {
                        return None;
                    }
                    let cmd_id = buf[6];
                    let val = buf[7];
                    buf.drain(..11);
                    match cmd_id {
                        CTRL_LISTENING_MODE => {
                            if let Some(mode) = anc_mode_from_byte(val) {
                                return Some(AapEvent::ListeningMode(mode));
                            }
                        }
                        CTRL_CONVERSATION_AWARENESS => {
                            if val == 0x01 || val == 0x02 {
                                return Some(AapEvent::ConversationAwareness(val == 0x01));
                            }
                        }
                        _ => {}
                    }
                }
                _ => {
                    // 未知 opcode：消费 4 字节头部，避免死循环并继续向后重同步
                    buf.drain(..AAP_HEADER.len());
                }
            }
            continue;
        }

        // 3. 不完整前缀：可能是 AAP_HEADER 或 AAP_HANDSHAKE_ACK_PREFIX 的开头，等待更多字节
        if buf.len() < 4
            && (AAP_HEADER.starts_with(buf) || AAP_HANDSHAKE_ACK_PREFIX.starts_with(buf))
        {
            return None;
        }

        // 4. 无法识别的前导字节：丢弃 1 字节重同步
        buf.remove(0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn 编码各类控制指令() {
        assert_eq!(
            encode_listening_mode(&AncMode::NoiseCancellation).unwrap(),
            vec![0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x0D, 0x02, 0x00, 0x00, 0x00]
        );
        assert_eq!(
            encode_listening_mode(&AncMode::Adaptive).unwrap(),
            vec![0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x0D, 0x04, 0x00, 0x00, 0x00]
        );
        assert!(encode_listening_mode(&AncMode::Custom("x".into())).is_none());

        assert_eq!(
            encode_conversation_awareness(true),
            vec![0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x28, 0x01, 0x00, 0x00, 0x00]
        );
        assert_eq!(
            encode_conversation_awareness(false),
            vec![0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x28, 0x02, 0x00, 0x00, 0x00]
        );
        assert_eq!(
            encode_ear_detection_config(true),
            vec![0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x0A, 0x01, 0x00, 0x00, 0x00]
        );
    }

    #[test]
    fn 解码三路与单路电量() {
        // 3 个组件：左(04)=80%充电(01)、右(02)=75%放电(02)、盒(08)=离线(04)
        let mut buf = vec![
            0x04, 0x00, 0x04, 0x00, 0x04, 0x00, 0x03,
            0x04, 0x01, 80, 0x01, 0x00,
            0x02, 0x01, 75, 0x02, 0x00,
            0x08, 0x01, 50, 0x04, 0x00,
        ];
        let ev = decode_next_frame(&mut buf).unwrap();
        assert!(buf.is_empty());
        assert_eq!(
            ev,
            AapEvent::Battery(BatteryInfo {
                left: Some(80),
                right: Some(75),
                case_box: None,
                single: None,
                charging_left: true,
                charging_right: false,
                charging_case: false,
                charging_single: false,
            })
        );

        // 单电量头戴：0x01 = 87% 未充电
        let mut single_buf = vec![
            0x04, 0x00, 0x04, 0x00, 0x04, 0x00, 0x01,
            0x01, 0x01, 87, 0x02, 0x00,
        ];
        let ev2 = decode_next_frame(&mut single_buf).unwrap();
        assert_eq!(
            ev2,
            AapEvent::Battery(BatteryInfo {
                single: Some(87),
                ..Default::default()
            })
        );
    }

    #[test]
    fn 解码入耳检测与对话感知() {
        let mut buf = vec![
            0x04, 0x00, 0x04, 0x00, 0x06, 0x00, 0x00, 0x01, // 左入耳、右离耳
            0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x28, 0x01, 0x00, 0x00, 0x00, // 对话感知开启
        ];
        assert_eq!(
            decode_next_frame(&mut buf),
            Some(AapEvent::EarDetection(WearState {
                left_in_ear: Some(true),
                right_in_ear: Some(false),
            }))
        );
        assert_eq!(
            decode_next_frame(&mut buf),
            Some(AapEvent::ConversationAwareness(true))
        );
        assert!(buf.is_empty());
    }

    #[test]
    fn 脏前缀重同步与半帧等待() {
        let mut buf = vec![0xAA, 0xBB, 0x04, 0x00, 0x04];
        assert_eq!(decode_next_frame(&mut buf), None);
        // 补齐剩余字节
        buf.extend_from_slice(&[0x00, 0x09, 0x00, 0x0D, 0x03, 0x00, 0x00, 0x00]);
        assert_eq!(
            decode_next_frame(&mut buf),
            Some(AapEvent::ListeningMode(AncMode::Transparency))
        );
        assert!(buf.is_empty());
    }
}
