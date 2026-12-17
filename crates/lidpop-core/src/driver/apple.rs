//! Apple / Beats 驱动：广播解析 + AAP 控制会话（L2CAP PSM 0x1001）。
//!
//! 跨平台策略：
//! - Windows / Linux：直接打开 L2CAP PSM 0x1001，由本模块 `AppleAapSession` 与 `aap` 编解码器收发帧；
//! - macOS：`bluetoothd` 独占 PSM 0x1001，由平台 HAL 原生适配层（CoreAudio 'lstm' + IOBluetoothDevice）接管控制。

use super::aap::{
    decode_next_frame, encode_conversation_awareness, encode_ear_detection_config,
    encode_listening_mode, AapEvent, AAP_PSM, AAP_REQUEST_NOTIFICATIONS, AAP_SET_FEATURE_FLAGS,
};
use super::*;
use crate::apple::{parse_apple_proximity, AppleModel};
use crate::model::{
    FeatureToggle, FormFactor, ModeCapability, NoiseControlCapability, TransportKind,
};

pub use super::aap::{anc_mode_byte, AAP_HANDSHAKE};

pub struct AppleDriver;

fn anc_capability(modes: &[AncMode]) -> Option<NoiseControlCapability> {
    Some(NoiseControlCapability {
        modes: modes.iter().cloned().map(ModeCapability::simple).collect(),
    })
}

fn capabilities_for(model: AppleModel) -> DeviceCapabilities {
    let transport = TransportKind::L2cap { psm: AAP_PSM };
    match model {
        // AirPods 2：没有降噪，UI 不能出现降噪控件
        AppleModel::AirPods1 | AppleModel::AirPods2 => DeviceCapabilities {
            form_factor: FormFactor::TwsWithCase,
            has_lid_event: true,
            has_wear_detection: true,
            noise_control: None,
            toggles: vec![],
            control_transport: transport,
        },
        AppleModel::AirPods3 => DeviceCapabilities {
            form_factor: FormFactor::TwsWithCase,
            has_lid_event: true,
            has_wear_detection: true,
            noise_control: None,
            toggles: vec![],
            control_transport: transport,
        },
        AppleModel::AirPodsPro => DeviceCapabilities {
            form_factor: FormFactor::TwsWithCase,
            has_lid_event: true,
            has_wear_detection: true,
            noise_control: anc_capability(&[
                AncMode::Off,
                AncMode::NoiseCancellation,
                AncMode::Transparency,
            ]),
            toggles: vec![],
            control_transport: transport,
        },
        AppleModel::AirPodsPro2 => DeviceCapabilities {
            form_factor: FormFactor::TwsWithCase,
            has_lid_event: true,
            has_wear_detection: true,
            noise_control: anc_capability(&[
                AncMode::Off,
                AncMode::NoiseCancellation,
                AncMode::Transparency,
                AncMode::Adaptive,
            ]),
            toggles: vec!["conversation_awareness".into()],
            control_transport: transport,
        },
        // Beats Studio Pro：[8] 含义未定，不当开合盖用；支持 关闭 / 降噪 / 通透
        AppleModel::BeatsStudioPro => DeviceCapabilities {
            form_factor: FormFactor::OverEarSingle,
            has_lid_event: false,
            has_wear_detection: false,
            noise_control: anc_capability(&[
                AncMode::Off,
                AncMode::NoiseCancellation,
                AncMode::Transparency,
            ]),
            toggles: vec![],
            control_transport: transport,
        },
        AppleModel::AirPodsMax | AppleModel::BeatsStudio3 | AppleModel::BeatsSoloPro => {
            DeviceCapabilities {
                form_factor: FormFactor::OverEarSingle,
                has_lid_event: false,
                has_wear_detection: false,
                noise_control: anc_capability(&[
                    AncMode::Off,
                    AncMode::NoiseCancellation,
                    AncMode::Transparency,
                ]),
                toggles: vec![],
                control_transport: transport,
            }
        }
        AppleModel::PowerbeatsPro | AppleModel::Unknown(_) => DeviceCapabilities {
            form_factor: FormFactor::TwsWithCase,
            has_lid_event: false,
            has_wear_detection: false,
            noise_control: None,
            toggles: vec![],
            control_transport: TransportKind::None,
        },
    }
}

impl AdvertisementParser for AppleDriver {
    fn matches(&self, adv: &RawBlePacket) -> bool {
        // 只认 Proximity Pairing（Type 0x07），邻居的 Watch / Handoff 等包直接略过
        adv.manufacturer_bytes(0x004C)
            .map(|b| b.first() == Some(&0x07))
            .unwrap_or(false)
    }

    fn parse(&self, adv: &RawBlePacket) -> Option<AdvertisementInfo> {
        let bytes = adv.manufacturer_bytes(0x004C)?;
        let p = parse_apple_proximity(&bytes)?;
        let caps = capabilities_for(p.model);

        let mut battery = BatteryInfo::default();
        if p.model.is_single_battery() {
            battery.single = p.single_battery;
            battery.charging_single = p.single_charging;
        } else {
            battery.left = p.left_battery;
            battery.right = p.right_battery;
            battery.case_box = p.case_battery;
            // charging_raw 是 [7] 高 nibble 的位掩码：bit0~2 才是充电标志，
            // bit3 常年为 1，不能当充电位。左右耳顺序受翻转位影响，这里先按未翻转处理，
            // AirPods 2 补录实测后再校准
            if !p.flipped {
                battery.charging_left = p.charging_raw & 0x01 != 0;
                battery.charging_right = p.charging_raw & 0x02 != 0;
            } else {
                battery.charging_left = p.charging_raw & 0x02 != 0;
                battery.charging_right = p.charging_raw & 0x01 != 0;
            }
            battery.charging_case = p.charging_raw & 0x04 != 0;
        }

        Some(AdvertisementInfo {
            device_id: format!("apple:{:04x}:{}", p.model_raw, adv.peripheral_id),
            brand: "apple".into(),
            name: p.model.display_name(),
            model_id: Some(format!("0x{:04X}", p.model_raw)),
            lid_open: None,
            lid_counter: if caps.has_lid_event {
                Some(p.lid_byte)
            } else {
                None
            },
            battery,
            wear: None,
            capabilities: caps,
            classic_mac: None,
            connected_host_tail: p.connected_host_tail,
            rssi: adv.rssi,
            is_primary_battery_source: true,
        })
    }
}

// ---------------------------------------------------------------------------
// AAP 会话
// ---------------------------------------------------------------------------

pub struct AppleAapSession {
    buf: Vec<u8>,
    ready: bool,
}

impl AppleAapSession {
    pub fn new() -> Self {
        Self {
            buf: Vec::new(),
            ready: false,
        }
    }
}

impl Default for AppleAapSession {
    fn default() -> Self {
        Self::new()
    }
}

impl ControlSession for AppleAapSession {
    fn on_open(&mut self) -> Vec<DriverOutput> {
        vec![DriverOutput::Send(AAP_HANDSHAKE.to_vec())]
    }

    fn on_bytes(&mut self, data: &[u8]) -> Vec<DriverOutput> {
        self.buf.extend_from_slice(data);
        let mut out = Vec::new();
        while let Some(ev) = decode_next_frame(&mut self.buf) {
            match ev {
                AapEvent::HandshakeAck => {
                    if !self.ready {
                        self.ready = true;
                        // 握手确认后立即开启扩展特性并订阅电量/入耳/降噪通知
                        out.push(DriverOutput::Send(AAP_SET_FEATURE_FLAGS.to_vec()));
                        out.push(DriverOutput::Send(AAP_REQUEST_NOTIFICATIONS.to_vec()));
                        out.push(DriverOutput::Ready);
                    }
                }
                AapEvent::Battery(battery) => {
                    out.push(DriverOutput::StateChanged(StatePatch {
                        battery: Some(battery),
                        ..Default::default()
                    }));
                }
                AapEvent::EarDetection(wear) => {
                    out.push(DriverOutput::StateChanged(StatePatch {
                        wear: Some(wear),
                        ..Default::default()
                    }));
                }
                AapEvent::ListeningMode(mode) => {
                    out.push(DriverOutput::StateChanged(StatePatch {
                        noise_control: Some(NoiseControlState {
                            mode,
                            level: None,
                            active_toggles: vec![],
                        }),
                        ..Default::default()
                    }));
                }
                AapEvent::ConversationAwareness(enabled) => {
                    out.push(DriverOutput::StateChanged(StatePatch {
                        toggles: Some(vec![FeatureToggle {
                            key: "conversation_awareness".into(),
                            label: "Conversation Awareness".into(),
                            enabled,
                        }]),
                        ..Default::default()
                    }));
                }
            }
        }
        out
    }

    fn command(&mut self, cmd: DeviceCommand) -> Vec<DriverOutput> {
        match cmd {
            DeviceCommand::SetNoiseMode { mode, .. } => {
                if !self.ready {
                    return vec![DriverOutput::Error(DriverError::NotReady)];
                }
                match encode_listening_mode(&mode) {
                    Some(frame) => vec![DriverOutput::Send(frame)],
                    None => vec![DriverOutput::Error(DriverError::Unsupported(format!(
                        "{mode:?}"
                    )))],
                }
            }
            DeviceCommand::SetToggle { key, enabled } => {
                if !self.ready {
                    return vec![DriverOutput::Error(DriverError::NotReady)];
                }
                match key.as_str() {
                    "conversation_awareness" => {
                        vec![DriverOutput::Send(encode_conversation_awareness(enabled))]
                    }
                    "ear_detection" => {
                        vec![DriverOutput::Send(encode_ear_detection_config(enabled))]
                    }
                    _ => vec![DriverOutput::Error(DriverError::Unsupported(key))],
                }
            }
            // AAP 的电量通知由设备主动推送，没有单独的查询指令
            DeviceCommand::RefreshBattery => vec![],
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn 包(hex_str: &str, id: &str) -> RawBlePacket {
        RawBlePacket {
            timestamp_ms: 0,
            event_kind: "m".into(),
            peripheral_id: id.into(),
            local_name: None,
            rssi: Some(-50),
            tx_power: None,
            manufacturer_data: [(0x004Cu16, hex_str.to_string())].into_iter().collect(),
            service_data: Default::default(),
            services: vec![],
        }
    }

    #[test]
    fn beats_广播解析() {
        let info = AppleDriver
            .parse(&包(
                "071901172000088007070404550f0faabbcc0000000000905cdbb2",
                "p1",
            ))
            .unwrap();
        assert_eq!(info.name, "Beats Studio Pro");
        assert_eq!(info.battery.single, Some(85));
        assert!(!info.battery.charging_single);
        assert_eq!(info.connected_host_tail, Some([0xaa, 0xbb, 0xcc]));
        assert!(!info.capabilities.has_lid_event);
        assert_eq!(info.lid_open, None);
        assert_eq!(info.capabilities.form_factor, FormFactor::OverEarSingle);

        let charging = AppleDriver
            .parse(&包(
                "071901172000089001070404d50f0faabbcc000000000017b3b038",
                "p1",
            ))
            .unwrap();
        assert!(charging.battery.charging_single);
    }

    #[test]
    fn airpods2_无降噪能力() {
        // 手工构造：左 8 右 7 盒 5，status 0x20 不翻转
        let info = AppleDriver
            .parse(&包(
                "07190 10f20 20 78 05 04 00".replace(' ', "").as_str(),
                "p",
            ))
            .unwrap_or_else(|| {
                AppleDriver
                    .parse(&包(
                        "0719010f2020780504000000000000000000000000000000",
                        "p",
                    ))
                    .unwrap()
            });
        assert!(info.capabilities.noise_control.is_none());
        assert_eq!(info.battery.left, Some(80));
        assert_eq!(info.battery.right, Some(70));
        assert_eq!(info.battery.case_box, Some(50));
    }

    #[test]
    fn 邻居的非_proximity_包不认领() {
        assert!(!AppleDriver.matches(&包("1006421da3d8f068", "n")));
    }

    #[test]
    fn aap_握手与降噪编码() {
        let mut s = AppleAapSession::new();
        let open = s.on_open();
        assert_eq!(open, vec![DriverOutput::Send(AAP_HANDSHAKE.to_vec())]);
        // 没握手前不让发指令
        assert_eq!(
            s.command(DeviceCommand::SetNoiseMode {
                mode: AncMode::Transparency,
                level: None
            }),
            vec![DriverOutput::Error(DriverError::NotReady)]
        );
        // 握手应答分两段到，收到后下发特性开启 + 通知订阅 + Ready
        assert!(s.on_bytes(&[0x01, 0x00]).is_empty());
        assert_eq!(
            s.on_bytes(&[0x04, 0x00, 0xAA]),
            vec![
                DriverOutput::Send(AAP_SET_FEATURE_FLAGS.to_vec()),
                DriverOutput::Send(AAP_REQUEST_NOTIFICATIONS.to_vec()),
                DriverOutput::Ready,
            ]
        );
        let out = s.command(DeviceCommand::SetNoiseMode {
            mode: AncMode::Transparency,
            level: None,
        });
        assert_eq!(
            out,
            vec![DriverOutput::Send(vec![
                0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x0D, 0x03, 0, 0, 0
            ])]
        );
        let ca = s.command(DeviceCommand::SetToggle {
            key: "conversation_awareness".into(),
            enabled: true,
        });
        assert_eq!(
            ca,
            vec![DriverOutput::Send(vec![
                0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x28, 0x01, 0, 0, 0
            ])]
        );
    }

    #[test]
    fn aap_降噪与电量入耳回报解析() {
        let mut s = AppleAapSession::new();
        let out = s.on_bytes(&[
            0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x0D, 0x02, 0, 0, 0, 0x04, 0x00, 0x04, 0x00, 0x06,
            0x00, 0x00, 0x01, 0x04, 0x00, 0x04, 0x00, 0x04, 0x00, 0x01, 0x01, 0x01, 90, 0x02, 0x00,
        ]);
        assert_eq!(out.len(), 3);
        match &out[0] {
            DriverOutput::StateChanged(p) => {
                assert_eq!(
                    p.noise_control.as_ref().unwrap().mode,
                    AncMode::NoiseCancellation
                )
            }
            o => panic!("意外输出: {o:?}"),
        }
        match &out[1] {
            DriverOutput::StateChanged(p) => {
                let w = p.wear.as_ref().unwrap();
                assert_eq!(w.left_in_ear, Some(true));
                assert_eq!(w.right_in_ear, Some(false));
            }
            o => panic!("意外输出: {o:?}"),
        }
        match &out[2] {
            DriverOutput::StateChanged(p) => {
                assert_eq!(p.battery.as_ref().unwrap().single, Some(90));
            }
            o => panic!("意外输出: {o:?}"),
        }
    }
}
