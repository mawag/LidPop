//! 基于 btleplug 的 BLE 广播扫描。
//!
//! Phase 0 只做被动扫描，把每个广播相关事件合并成 `RawBlePacket` 推给上层。

use crate::model::RawBlePacket;
use btleplug::api::{
    Central, CentralEvent, CentralState, Manager as _, Peripheral as _, ScanFilter,
};
use btleplug::platform::{Adapter, Manager, PeripheralId};
use futures::StreamExt;
use log::{debug, error, info, warn};
use std::collections::BTreeMap;
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::sync::mpsc;
use tokio::task::JoinHandle;

#[derive(Debug, thiserror::Error)]
pub enum BleError {
    #[error("Bluetooth error: {0}")]
    Btle(#[from] btleplug::Error),
    #[error("No available Bluetooth adapter found")]
    NoAdapter,
}

/// 扫描句柄，丢弃或调用 stop 即停止扫描
pub struct ScanHandle {
    adapter: Adapter,
    task: JoinHandle<()>,
}

impl ScanHandle {
    pub async fn stop(self) {
        info!("停止 BLE 扫描");
        let _ = self.adapter.stop_scan().await;
        self.task.abort();
    }
}

pub struct BleScanner;

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

impl BleScanner {
    /// 启动扫描，返回广播记录接收端与停止句柄
    pub async fn start_scan() -> Result<(mpsc::Receiver<RawBlePacket>, ScanHandle), BleError> {
        let manager = Manager::new().await.inspect_err(|e| {
            error!("创建蓝牙 Manager 失败: {e}");
        })?;
        let adapters = manager.adapters().await.inspect_err(|e| {
            error!("枚举蓝牙适配器失败: {e}");
        })?;
        debug!("发现 {} 个蓝牙适配器", adapters.len());
        let adapter = adapters.into_iter().next().ok_or_else(|| {
            error!("未找到可用的蓝牙适配器");
            BleError::NoAdapter
        })?;

        let mut events = adapter.events().await.inspect_err(|e| {
            error!("订阅蓝牙事件失败: {e}");
        })?;
        // 默认过滤器即不过滤；重复广播是否上报取决于系统后端，Phase 0 要实测这一点
        adapter
            .start_scan(ScanFilter::default())
            .await
            .inspect_err(|e| {
                error!("启动 BLE 扫描失败: {e}");
            })?;
        info!("BLE 扫描已启动");

        let (tx, rx) = mpsc::channel(1024);
        let task_adapter = adapter.clone();
        let task = tokio::spawn(async move {
            while let Some(event) = events.next().await {
                let (id, kind, mfr_ev, svc_data_ev, svcs_ev) = match event {
                    CentralEvent::StateUpdate(state) => {
                        // macOS 休眠唤醒或蓝牙开关重置时，btleplug 会在 PoweredOff 时把 scanning 置为 false，
                        // 恢复 PoweredOn 后必须主动重新调用 start_scan，否则扫描会永久静默。
                        match state {
                            CentralState::PoweredOn => {
                                info!("蓝牙适配器已开启/恢复，重新启动 BLE 扫描");
                                if let Err(e) = task_adapter.start_scan(ScanFilter::default()).await
                                {
                                    error!("蓝牙恢复后重启 BLE 扫描失败: {e}");
                                }
                            }
                            CentralState::PoweredOff => {
                                warn!("蓝牙适配器已关闭，BLE 扫描暂停，等待恢复");
                            }
                            CentralState::Unknown => {
                                debug!("蓝牙适配器状态变为未知/重置中");
                            }
                        }
                        continue;
                    }
                    CentralEvent::DeviceDiscovered(id) => (id, "discovered", None, None, None),
                    CentralEvent::DeviceUpdated(id) => (id, "updated", None, None, None),
                    CentralEvent::ManufacturerDataAdvertisement {
                        id,
                        manufacturer_data,
                    } => (id, "manufacturer_data", Some(manufacturer_data), None, None),
                    CentralEvent::ServiceDataAdvertisement { id, service_data } => {
                        (id, "service_data", None, Some(service_data), None)
                    }
                    CentralEvent::ServicesAdvertisement { id, services } => {
                        (id, "services", None, None, Some(services))
                    }
                    _ => continue,
                };
                if let Some(pkt) =
                    build_packet(&task_adapter, id, kind, mfr_ev, svc_data_ev, svcs_ev).await
                {
                    if tx.send(pkt).await.is_err() {
                        debug!("广播接收端已关闭，停止转发");
                        break;
                    }
                }
            }
            info!("BLE 事件流结束");
        });

        Ok((rx, ScanHandle { adapter, task }))
    }
}

/// 把事件携带的数据与外设当前属性合并成一条记录；事件里的最新数据优先
async fn build_packet(
    adapter: &Adapter,
    id: PeripheralId,
    kind: &str,
    mfr_ev: Option<std::collections::HashMap<u16, Vec<u8>>>,
    svc_data_ev: Option<std::collections::HashMap<uuid::Uuid, Vec<u8>>>,
    svcs_ev: Option<Vec<uuid::Uuid>>,
) -> Option<RawBlePacket> {
    let peripheral = adapter.peripheral(&id).await.ok()?;
    let props = peripheral.properties().await.ok().flatten();

    let mut manufacturer_data: BTreeMap<u16, String> = BTreeMap::new();
    let mut service_data: BTreeMap<String, String> = BTreeMap::new();
    let mut services: Vec<String> = Vec::new();
    let (mut local_name, mut rssi, mut tx_power) = (None, None, None);

    if let Some(p) = props {
        local_name = p.local_name;
        rssi = p.rssi;
        tx_power = p.tx_power_level;
        for (k, v) in p.manufacturer_data {
            manufacturer_data.insert(k, hex::encode(v));
        }
        for (k, v) in p.service_data {
            service_data.insert(k.to_string(), hex::encode(v));
        }
        services = p.services.iter().map(|u| u.to_string()).collect();
    }
    if let Some(m) = mfr_ev {
        for (k, v) in m {
            manufacturer_data.insert(k, hex::encode(v));
        }
    }
    if let Some(s) = svc_data_ev {
        for (k, v) in s {
            service_data.insert(k.to_string(), hex::encode(v));
        }
    }
    if let Some(s) = svcs_ev {
        services = s.iter().map(|u| u.to_string()).collect();
    }

    Some(RawBlePacket {
        timestamp_ms: now_ms(),
        event_kind: kind.to_string(),
        peripheral_id: id.to_string(),
        local_name,
        rssi,
        tx_power,
        manufacturer_data,
        service_data,
        services,
    })
}
