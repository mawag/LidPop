//! Apple Continuity Proximity Pairing（Company ID 0x004C，Type 0x07）预览解析器。
//!
//! 注意：偏移与位定义来自开源社区资料，尚未经本项目实机验证。
//! 这里除了解码，还把状态字节、Lid 字节等原样保留，方便 Phase 0 边开关盖边核对。
//! 输入 payload 为 Manufacturer Data 去掉 2 字节 Company ID 之后的内容，payload[0] 应为 0x07。

/// 已知的 Apple / Beats 型号
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AppleModel {
    AirPods1,
    AirPods2,
    AirPods3,
    AirPods4,
    AirPods4Anc,
    AirPodsPro,
    AirPodsPro2,
    AirPodsMax,
    BeatsStudioPro,
    BeatsStudio3,
    BeatsSoloPro,
    PowerbeatsPro,
    Unknown(u16),
}

impl AppleModel {
    /// 由 2 字节 Model ID（高字节在前）映射型号
    pub fn from_id(id: u16) -> Self {
        match id {
            0x0220 => Self::AirPods1,
            0x0F20 => Self::AirPods2,
            0x1320 => Self::AirPods3,
            0x1920 => Self::AirPods4,
            0x1B20 => Self::AirPods4Anc,
            0x0E20 => Self::AirPodsPro,
            0x1420 | 0x2420 => Self::AirPodsPro2,
            0x0A20 => Self::AirPodsMax,
            0x1720 => Self::BeatsStudioPro,
            0x0920 => Self::BeatsStudio3,
            0x0C20 => Self::BeatsSoloPro,
            0x0B20 => Self::PowerbeatsPro,
            other => Self::Unknown(other),
        }
    }

    pub fn display_name(&self) -> String {
        match self {
            Self::AirPods1 => "AirPods 1".into(),
            Self::AirPods2 => "AirPods 2".into(),
            Self::AirPods3 => "AirPods 3".into(),
            Self::AirPods4 => "AirPods 4".into(),
            Self::AirPods4Anc => "AirPods 4 (ANC)".into(),
            Self::AirPodsPro => "AirPods Pro".into(),
            Self::AirPodsPro2 => "AirPods Pro 2".into(),
            Self::AirPodsMax => "AirPods Max".into(),
            Self::BeatsStudioPro => "Beats Studio Pro".into(),
            Self::BeatsStudio3 => "Beats Studio3".into(),
            Self::BeatsSoloPro => "Beats Solo Pro".into(),
            Self::PowerbeatsPro => "Powerbeats Pro".into(),
            Self::Unknown(id) => format!("Unknown Model 0x{id:04X}"),
        }
    }

    /// 头戴式设备只有单个电量
    pub fn is_single_battery(&self) -> bool {
        matches!(
            self,
            Self::AirPodsMax | Self::BeatsStudioPro | Self::BeatsStudio3 | Self::BeatsSoloPro
        )
    }
}

/// 解析预览结果
#[derive(Debug, Clone)]
pub struct AppleProximityPreview {
    pub model: AppleModel,
    pub model_raw: u16,
    /// payload[2]：0x01 已配对，0x00 配对模式
    pub pairing_mode: u8,
    /// payload[5]：状态字节，原样保留
    pub status_byte: u8,
    /// 左右耳是否翻转（按社区资料：bit5 为 0 时翻转），待实测
    pub flipped: bool,
    pub left_battery: Option<u8>,
    pub right_battery: Option<u8>,
    pub case_battery: Option<u8>,
    /// 头戴式的单电量
    pub single_battery: Option<u8>,
    /// 头戴式单电量是否在充电（仅头戴式有意义，TWS 恒为 false）
    pub single_charging: bool,
    /// 已连接主机的蓝牙地址尾 3 字节（正序）。目前只有 Beats Studio Pro 实测过，其他型号恒为 None
    pub connected_host_tail: Option<[u8; 3]>,
    /// payload[7] 高 4 位：充电标志，原样保留
    pub charging_raw: u8,
    /// payload[8]：Lid 状态 / 计数，原样保留
    pub lid_byte: u8,
    pub color_byte: Option<u8>,
}

/// 把 0..=10 的 nibble 转成百分比，0xF 表示不可用
fn nibble_to_percent(n: u8) -> Option<u8> {
    match n {
        0..=10 => Some(n * 10),
        _ => None,
    }
}

pub fn parse_apple_proximity(payload: &[u8]) -> Option<AppleProximityPreview> {
    if payload.len() < 9 || payload[0] != 0x07 {
        return None;
    }
    let model_raw = u16::from_be_bytes([payload[3], payload[4]]);
    let model = AppleModel::from_id(model_raw);
    let status_byte = payload[5];
    let flipped = (status_byte & 0x20) == 0;

    let hi = payload[6] >> 4;
    let lo = payload[6] & 0x0F;
    // 翻转时高低 nibble 对应的左右耳互换
    let (left_nib, right_nib) = if flipped { (hi, lo) } else { (lo, hi) };

    let (left, right, single, single_charging) = if model == AppleModel::BeatsStudioPro {
        // Beats Studio Pro（实测）：[12] 低 7 位是 1% 精度电量，bit7 是充电；
        // [6] 低 nibble 只是 10% 档，当兜底用；[7] 的 0x10 位和 [12] bit7 同步翻转。
        let b12 = payload.get(12).copied();
        let precise = b12.map(|b| b & 0x7F).filter(|v| *v <= 100);
        let single = precise.or_else(|| nibble_to_percent(lo));
        let charging = b12.map(|b| (b & 0x80) != 0).unwrap_or(false) || (payload[7] & 0x10) != 0;
        (None, None, single, charging)
    } else if model.is_single_battery() {
        // 其他头戴式（AirPods Max 等）没实测过，沿用社区资料的 nibble 读法。
        // 但 hi 为 0 而 lo 有值时，说明有效电量在低 nibble，别把 0 当成 0%
        let s = if hi == 0 && (1..=10).contains(&lo) {
            nibble_to_percent(lo)
        } else {
            nibble_to_percent(hi).or_else(|| nibble_to_percent(lo))
        };
        (None, None, s, (payload[7] & 0x10) != 0)
    } else {
        // TWS：保持原有逻辑，AirPods 2 还没实测，不动
        (
            nibble_to_percent(left_nib),
            nibble_to_percent(right_nib),
            None,
            false,
        )
    };

    // Beats 的 [15..17] 在已连接状态（[10][11] = 04 04）下是主机地址尾 3 字节
    // 诊断：日志里 Beats 一直显示"未连本机"，但系统认为已连接。把判断用到的原始字节打出来，
    // 方便对照本机蓝牙地址，定位是标志位不成立还是尾号不是本机
    if model == AppleModel::BeatsStudioPro && payload.len() >= 18 {
        log::debug!(
            "Beats 载荷 flags[10][11]={:02x}{:02x} tail[15..18]={:02x}:{:02x}:{:02x} 满足已连接标志={}",
            payload[10],
            payload[11],
            payload[15],
            payload[16],
            payload[17],
            payload[10] == 0x04 && payload[11] == 0x04
        );
    }
    let connected_host_tail = if model == AppleModel::BeatsStudioPro
        && payload.len() >= 18
        && payload[10] == 0x04
        && payload[11] == 0x04
    {
        Some([payload[15], payload[16], payload[17]])
    } else {
        None
    };

    Some(AppleProximityPreview {
        model,
        model_raw,
        pairing_mode: payload[2],
        status_byte,
        flipped,
        left_battery: left,
        right_battery: right,
        case_battery: if model.is_single_battery() {
            None
        } else {
            nibble_to_percent(payload[7] & 0x0F)
        },
        single_battery: single,
        single_charging,
        connected_host_tail,
        charging_raw: payload[7] >> 4,
        lid_byte: payload[8],
        color_byte: payload.get(9).copied(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn 解析_airpods2() {
        // 型号 0x0F20，状态 0x20（未翻转），左耳 8、右耳 7、盒 5
        let p = [0x07, 0x19, 0x01, 0x0F, 0x20, 0x20, 0x78, 0x05, 0x04, 0x00];
        let r = parse_apple_proximity(&p).unwrap();
        assert_eq!(r.model, AppleModel::AirPods2);
        assert!(!r.flipped);
        assert_eq!(r.left_battery, Some(80));
        assert_eq!(r.right_battery, Some(70));
        assert_eq!(r.case_battery, Some(50));
        assert_eq!(r.single_battery, None);
        assert_eq!(r.lid_byte, 0x04);
    }

    fn 取载荷(h: &str) -> Vec<u8> {
        hex::decode(h).unwrap()
    }

    #[test]
    fn beats_真机_87_未连接未充电() {
        // 第一轮采样：真实电量 87%，[6]=0x08（高 nibble 为 0，不能解成 0%）
        let p = 取载荷("071901172000088081070000570f0f08000000000000007a50eb70");
        let r = parse_apple_proximity(&p).unwrap();
        assert_eq!(r.model, AppleModel::BeatsStudioPro);
        assert_eq!(r.single_battery, Some(87));
        assert!(!r.single_charging);
        assert_eq!(r.connected_host_tail, None);
        assert_eq!(r.left_battery, None);
        assert_eq!(r.case_battery, None);
    }

    #[test]
    fn beats_真机_85_已连_mac() {
        let p = 取载荷("071901172000088007070404550f0faabbcc0000000000905cdbb2");
        let r = parse_apple_proximity(&p).unwrap();
        assert_eq!(r.single_battery, Some(85));
        assert!(!r.single_charging);
        assert_eq!(r.connected_host_tail, Some([0xaa, 0xbb, 0xcc]));
    }

    #[test]
    fn beats_真机_充电中() {
        let p = 取载荷("071901172000089001070404d50f0faabbcc000000000017b3b038");
        let r = parse_apple_proximity(&p).unwrap();
        assert_eq!(r.single_battery, Some(85));
        assert!(r.single_charging);
    }

    #[test]
    fn beats_短包兜底读_nibble() {
        // 没有 [12]：退回 [6] 低 nibble（10% 档）
        let p = [0x07, 0x19, 0x01, 0x17, 0x20, 0x00, 0x08, 0x80, 0x01, 0x07];
        let r = parse_apple_proximity(&p).unwrap();
        assert_eq!(r.single_battery, Some(80));
        assert!(!r.single_charging);
    }

    #[test]
    fn 忽略非_proximity_类型() {
        assert!(
            parse_apple_proximity(&[0x10, 0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
                .is_none()
        );
    }

    #[test]
    fn 短包不_panic() {
        assert!(parse_apple_proximity(&[0x07, 0x19]).is_none());
        assert!(parse_apple_proximity(&[]).is_none());
    }

    #[test]
    fn 翻转位交换左右耳() {
        // status 0x00 => bit5 为 0 => 翻转：高 nibble 为左耳
        let p = [0x07, 0x19, 0x01, 0x0F, 0x20, 0x00, 0x78, 0x05, 0x00, 0x00];
        let r = parse_apple_proximity(&p).unwrap();
        assert!(r.flipped);
        assert_eq!(r.left_battery, Some(70));
        assert_eq!(r.right_battery, Some(80));
    }
}
