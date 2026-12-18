//! 声明式驱动占位：从 manifest.json 匹配固定厂商前缀的设备，四期再完善。

use super::*;
use crate::model::{FormFactor, TransportKind};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeclarativeManifest {
    pub plugin_id: String,
    pub brand: String,
    pub name: String,
    pub company_id: u16,
    pub payload_prefix_hex: String,
    pub form_factor: FormFactor,
}

pub struct DeclarativeDriver {
    manifests: Vec<DeclarativeManifest>,
}

impl DeclarativeDriver {
    pub fn empty() -> Self {
        Self {
            manifests: Vec::new(),
        }
    }

    pub fn from_manifests(manifests: Vec<DeclarativeManifest>) -> Self {
        Self { manifests }
    }

    fn find_match(&self, adv: &RawBlePacket) -> Option<(&DeclarativeManifest, Vec<u8>)> {
        for m in &self.manifests {
            let Some(bytes) = adv.manufacturer_bytes(m.company_id) else {
                continue;
            };
            let Ok(prefix) = hex::decode(&m.payload_prefix_hex) else {
                continue;
            };
            if bytes.starts_with(&prefix) {
                return Some((m, bytes));
            }
        }
        None
    }
}

impl AdvertisementParser for DeclarativeDriver {
    fn matches(&self, adv: &RawBlePacket) -> bool {
        self.find_match(adv).is_some()
    }

    fn parse(&self, adv: &RawBlePacket) -> Option<AdvertisementInfo> {
        let (m, _) = self.find_match(adv)?;
        Some(AdvertisementInfo {
            device_id: format!("decl:{}:{}", m.plugin_id, adv.peripheral_id),
            brand: m.brand.clone(),
            name: m.name.clone(),
            has_explicit_name: false,
            model_id: None,
            lid_open: None,
            lid_counter: None,
            battery: BatteryInfo::default(),
            wear: None,
            capabilities: DeviceCapabilities {
                form_factor: m.form_factor,
                has_lid_event: false,
                has_wear_detection: false,
                noise_control: None,
                toggles: vec![],
                control_transport: TransportKind::None,
            },
            classic_mac: None,
            connected_host_tail: None,
            rssi: adv.rssi,
            is_primary_battery_source: true,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn 声明式_manifest_匹配() {
        let m: DeclarativeManifest = serde_json::from_str(
            r#"{"plugin_id":"p1","brand":"demo","name":"Demo Buds","company_id":1234,"payload_prefix_hex":"aa55","form_factor":"TwsWithCase"}"#,
        )
        .unwrap();
        let d = DeclarativeDriver::from_manifests(vec![m]);
        let pkt = RawBlePacket {
            timestamp_ms: 0,
            event_kind: "m".into(),
            peripheral_id: "x".into(),
            local_name: None,
            rssi: Some(-50),
            tx_power: None,
            manufacturer_data: [(1234, "aa550102".into())].into_iter().collect(),
            service_data: Default::default(),
            services: vec![],
        };
        assert!(d.matches(&pkt));
        assert_eq!(d.parse(&pkt).unwrap().name, "Demo Buds");
    }
}
