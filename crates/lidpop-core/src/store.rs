//! 设备指纹绑定与持久化。
//!
//! macOS 看不到广播设备的真实 MAC，要把广播里的设备精确对到系统已配对设备：
//! 1. 广播里自带经典蓝牙 MAC（如 Redmi 的 0xFF00）→ 精确匹配；
//! 2. 用户手动绑定或系统自动写入的精确绑定表（兼容旧版小米 12 位 hex 指纹前缀）→ 精确匹配；
//!
//! 严禁按设备名称猜测匹配，未命中一律返回 `Unmatched`。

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

    /// 按归一化经典蓝牙 MAC 反查已持久化绑定（供无广播时还原精确品牌与型号）
    pub fn find_by_address(&self, address: &str) -> Option<&DeviceBinding> {
        let want = normalize_mac(address);
        self.bindings
            .values()
            .find(|b| normalize_mac(&b.paired_address) == want)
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
        // 2. 精确绑定表（兼容小米从旧 12 位 hex 指纹收敛到 10 位指纹的迁移）
        let binding = self.bindings.get(&device.id).or_else(|| {
            if device.brand.eq_ignore_ascii_case("xiaomi") {
                self.bindings
                    .iter()
                    .find(|(k, _)| k.len() == device.id.len() + 2 && k.starts_with(&device.id))
                    .map(|(_, v)| v)
            } else {
                None
            }
        });
        if let Some(b) = binding {
            let want = normalize_mac(&b.paired_address);
            if let Some(p) = paired.iter().find(|p| normalize_mac(&p.address) == want) {
                return BindingResolution::Matched(p.clone());
            }
        }
        // 严禁按设备名称猜测匹配
        BindingResolution::Unmatched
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
            sdp_uuids: vec![],
        }
    }

    #[test]
    fn 经典_mac_精确匹配() {
        let paired = vec![
            配对("随便什么名字", "02-00-00-44-55-66"),
            配对("别的", "11:22:33:44:55:66"),
        ];
        let d = 设备("x", "Redmi Buds 5 Pro", "xiaomi", Some("02:00:00:44:55:66"));
        let r = BindingStore::default().resolve(&d, &paired);
        assert_eq!(r, BindingResolution::Matched(paired[0].clone()));
    }

    #[test]
    fn 同名但无_mac_且未绑定一律返回未匹配() {
        let d = 设备("a", "AirPods 2", "apple", None);
        let one = vec![配对("AirPods 2", "aa:aa:aa:aa:aa:01")];
        assert_eq!(
            BindingStore::default().resolve(&d, &one),
            BindingResolution::Unmatched
        );
        assert_eq!(
            BindingStore::default().resolve(&d, &[]),
            BindingResolution::Unmatched
        );
    }

    #[test]
    fn 手动绑定精确匹配_且兼容小米旧12位指纹() {
        let d = 设备("a", "AirPods 2", "apple", None);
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

        let xm_old = "xiaomi:2717:506c:a1b2c3d4e5f6";
        s.bind(DeviceBinding {
            device_id: xm_old.into(),
            paired_address: "00:bb:43:7c:ba:2b".into(),
            paired_name: "自定义耳机".into(),
            custom_name: None,
            last_bound_ms: 0,
        });
        let xm_new = 设备(
            "xiaomi:2717:506c:a1b2c3d4e5",
            "Redmi Buds 5 Pro",
            "xiaomi",
            None,
        );
        let xm_paired = vec![配对("自定义耳机", "00:bb:43:7c:ba:2b")];
        assert_eq!(
            s.resolve(&xm_new, &xm_paired),
            BindingResolution::Matched(xm_paired[0].clone())
        );
        assert_eq!(
            s.find_by_address("00-BB-43-7C-BA-2B").unwrap().device_id,
            xm_old
        );
    }

    #[test]
    fn 不会把任意设备按名字误匹配() {
        let d = 设备("b", "Beats Studio Pro", "apple", None);
        let paired = vec![
            PairedDeviceInfo {
                vendor_id: Some(0x004C),
                product_id: Some(0x200F),
                ..配对("Beats Studio Pro", "02:00:00:11:22:33")
            },
            配对("My Apple Watch", "02:00:00:77:88:99"),
        ];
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
