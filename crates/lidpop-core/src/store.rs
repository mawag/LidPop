//! 设备指纹绑定与持久化。
//!
//! macOS 看不到广播设备的真实 MAC，要把广播里的设备对到系统已配对设备：
//! 1. 广播里自带经典蓝牙 MAC（Redmi 的 0xFF00）→ 精确匹配；
//! 2. 用户手动绑定过 → 用绑定表；
//! 3. 按品牌/型号关键词在已配对列表里找，唯一才算自动匹配，多台就让用户选。

use crate::hal::PairedDeviceInfo;
use crate::model::HeadphoneState;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::Path;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceBinding {
    pub device_id: String,
    pub paired_address: String,
    pub paired_name: String,
    #[serde(default)]
    pub custom_name: Option<String>,
    #[serde(default)]
    pub last_bound_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BindingResolution {
    Matched(PairedDeviceInfo),
    Ambiguous(Vec<PairedDeviceInfo>),
    Unmatched,
}

#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    #[error("Failed to read or write bindings file: {0}")]
    Io(#[from] std::io::Error),
    #[error("Invalid bindings file format: {0}")]
    Parse(#[from] serde_json::Error),
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct BindingStore {
    bindings: BTreeMap<String, DeviceBinding>,
}

/// 统一成小写冒号分隔，`00-BB-43` 和 `00:bb:43` 视为同一个
pub fn normalize_mac(s: &str) -> String {
    s.trim().to_ascii_lowercase().replace('-', ":")
}

impl BindingStore {
    pub fn load_or_default(path: &Path) -> Result<Self, StoreError> {
        match std::fs::read_to_string(path) {
            Ok(s) => Ok(serde_json::from_str(&s)?),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Self::default()),
            Err(e) => Err(e.into()),
        }
    }

    pub fn save(&self, path: &Path) -> Result<(), StoreError> {
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        std::fs::write(path, serde_json::to_string_pretty(self)?)?;
        Ok(())
    }

    pub fn bind(&mut self, binding: DeviceBinding) {
        self.bindings.insert(binding.device_id.clone(), binding);
    }

    pub fn unbind(&mut self, device_id: &str) -> Option<DeviceBinding> {
        self.bindings.remove(device_id)
    }

    pub fn get(&self, device_id: &str) -> Option<&DeviceBinding> {
        self.bindings.get(device_id)
    }

    pub fn list(&self) -> Vec<DeviceBinding> {
        self.bindings.values().cloned().collect()
    }

    pub fn resolve(
        &self,
        device: &HeadphoneState,
        paired: &[PairedDeviceInfo],
    ) -> BindingResolution {
        // 1. 广播自带的经典蓝牙 MAC，精确匹配
        if let Some(mac) = &device.classic_mac {
            let want = normalize_mac(mac);
            if let Some(p) = paired.iter().find(|p| normalize_mac(&p.address) == want) {
                return BindingResolution::Matched(p.clone());
            }
        }
        // 2. 手动绑定表
        if let Some(b) = self.bindings.get(&device.id) {
            let want = normalize_mac(&b.paired_address);
            if let Some(p) = paired.iter().find(|p| normalize_mac(&p.address) == want) {
                return BindingResolution::Matched(p.clone());
            }
        }
        // 3. 按设备名称找候选（不再用泛品牌名去搜，并排除手表/手机/键鼠等非耳机设备）
        let name = device.name.to_lowercase();
        if name.is_empty() {
            return BindingResolution::Unmatched;
        }
        let non_headphone = [
            "watch", "手机", "iphone", "ipad", "keyboard", "mouse", "trackpad", "macbook",
        ];
        let cands: Vec<PairedDeviceInfo> = paired
            .iter()
            .filter(|p| {
                let pn = p.name.to_lowercase();
                if non_headphone.iter().any(|kw| pn.contains(kw)) {
                    return false;
                }
                pn.contains(&name) || name.contains(&pn)
            })
            .cloned()
            .collect();
        match cands.len() {
            0 => BindingResolution::Unmatched,
            1 => BindingResolution::Matched(cands.into_iter().next().unwrap()),
            _ => BindingResolution::Ambiguous(cands),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::*;

    fn 设备(id: &str, name: &str, brand: &str, mac: Option<&str>) -> HeadphoneState {
        HeadphoneState {
            id: id.into(),
            name: name.into(),
            brand: brand.into(),
            model_id: None,
            connection: ConnectionState::NearbyAdvertised,
            rssi: None,
            lid_open: None,
            battery: BatteryInfo::default(),
            wear: None,
            noise_control: None,
            toggles: vec![],
            capabilities: DeviceCapabilities {
                form_factor: FormFactor::TwsWithCase,
                has_lid_event: false,
                has_wear_detection: false,
                noise_control: None,
                toggles: vec![],
                control_transport: TransportKind::None,
            },
            animation_path: None,
            last_seen_ms: 0,
            classic_mac: mac.map(|s| s.to_string()),
            connected_host_tail: None,
        }
    }

    fn 配对(name: &str, addr: &str) -> PairedDeviceInfo {
        PairedDeviceInfo {
            name: name.into(),
            address: addr.into(),
            connected: true,
            vendor_id: None,
            product_id: None,
        }
    }

    #[test]
    fn 经典_mac_精确匹配() {
        let paired = vec![
            配对("随便什么名字", "02-00-00-44-55-66"),
            配对("别的", "11:22:33:44:55:66"),
        ];
        let d = 设备("x", "Redmi Buds 5 Pro", "Xiaomi", Some("02:00:00:44:55:66"));
        let r = BindingStore::default().resolve(&d, &paired);
        assert_eq!(r, BindingResolution::Matched(paired[0].clone()));
    }

    #[test]
    fn 名称唯一自动匹配_多台要手选() {
        let d = 设备("a", "AirPods 2", "Apple", None);
        let one = vec![配对("AirPods 2", "aa:aa:aa:aa:aa:01")];
        assert!(matches!(
            BindingStore::default().resolve(&d, &one),
            BindingResolution::Matched(_)
        ));
        let two = vec![
            配对("AirPods 2", "aa:aa:aa:aa:aa:01"),
            配对("AirPods 2", "aa:aa:aa:aa:aa:02"),
        ];
        assert!(
            matches!(BindingStore::default().resolve(&d, &two), BindingResolution::Ambiguous(v) if v.len() == 2)
        );
        assert_eq!(
            BindingStore::default().resolve(&d, &[]),
            BindingResolution::Unmatched
        );
    }

    #[test]
    fn 手动绑定优先于关键词() {
        let d = 设备("a", "AirPods 2", "Apple", None);
        let two = vec![
            配对("AirPods 2", "aa:aa:aa:aa:aa:01"),
            配对("AirPods 2", "aa:aa:aa:aa:aa:02"),
        ];
        let mut s = BindingStore::default();
        s.bind(DeviceBinding {
            device_id: "a".into(),
            paired_address: "AA-AA-AA-AA-AA-02".into(),
            paired_name: "AirPods 2".into(),
            custom_name: None,
            last_bound_ms: 0,
        });
        assert_eq!(
            s.resolve(&d, &two),
            BindingResolution::Matched(two[1].clone())
        );
    }

    #[test]
    fn 不会把_beats_误匹配到_apple_watch() {
        let d = 设备("b", "Beats Studio Pro", "apple", None);
        let paired = vec![
            配对("My Apple Watch", "02:00:00:77:88:99"),
            配对("My Headphones", "02:00:00:11:22:33"),
        ];
        // 自定义名字叫 My Headphones 时应返回 Unmatched（让用户手动绑定一次），绝不能匹配到 Apple Watch
        assert_eq!(
            BindingStore::default().resolve(&d, &paired),
            BindingResolution::Unmatched
        );
    }

    #[test]
    fn 绑定读写往返() {
        let path =
            std::env::temp_dir().join(format!("lidpop-bindings-{}.json", std::process::id()));
        let mut s = BindingStore::default();
        s.bind(DeviceBinding {
            device_id: "d1".into(),
            paired_address: "00:00:00:00:00:01".into(),
            paired_name: "n".into(),
            custom_name: Some("我的耳机".into()),
            last_bound_ms: 5,
        });
        s.save(&path).unwrap();
        let back = BindingStore::load_or_default(&path).unwrap();
        assert_eq!(
            back.get("d1").unwrap().custom_name.as_deref(),
            Some("我的耳机")
        );
        let _ = std::fs::remove_file(&path);
    }
}
