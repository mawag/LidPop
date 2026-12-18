# 蓝牙耳机互操作协议参考

这篇文档整理了 LidPop 在设计统一设备模型时调研的六大耳机生态通信方式。其中 Apple/Beats 与 Xiaomi/Redmi 已在本项目完成实机验证，其余厂商整理自开源社区公开的互操作协议资料，用于约束统一模型设计。

## 1. 六大生态横向对比

| 维度 | Apple / Beats | Xiaomi / Redmi | Huawei | Samsung | Sony | Bose |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **BLE 广播** | Company ID `0x004C`，Type `0x07` | Service Data `0xFD2D` + `0x038F` + `0xFF00`（含经典蓝牙 MAC） | 无统一公开开盖广播 | 有 BLE 广播 | 无公开开盖广播资料 | 无公开开盖广播资料 |
| **控制通道** | Classic **L2CAP**（PSM `0x1001`） | Classic **RFCOMM** | Classic **RFCOMM / SPP** | Classic **RFCOMM** | Classic **RFCOMM** | Classic **RFCOMM**（部分新款支持 GATT） |
| **服务标识** | PSM `0x1001` | SDP `xiaoai`（`0xFD2D`，通道 24） | 标准 SPP `0x1101`（常见通道 1 / 16） | `GEARMANAGER`（`2e73a4ad-...`，常见通道 27） | v1 `96CC203E-...` / v2 `956C7B26-...` | 常见通道 2 / 8 |
| **帧封装** | `04 00 04 00` 头 + 定长命令 | `FE DC BA ... EF` | `5A <len> 00 <cmd> <TLV> <crc>` | `FD ... DD` | `3E ... 3C`（带转义） | `[Block][Func][Flags][Len][Payload]` |
| **鉴权** | 握手后即可通信 | Bluetooth E21 (SAFER+) 双向挑战 | 无强制鉴权 | 无强制鉴权 | v2 需初始化握手 + 逐帧 ACK | 部分型号需先查询 Product Info |
| **降噪形态** | 离散模式（Off / ANC / 通透 / 自适应） | 模式 + 档位字节 | 模式 + 离散档位 | Off / ANC / 环境音多档 | 环境音 0~20 连续强度 + 人声聚焦 | 老款离散 / 新款 0~10 连续 + 预设 |
| **社区参考** | `capod` / `librepods` / `BeatsBar` | `BudsLink` / `MiBudsClient` / `Gadgetbridge` | `OpenFreebuds` | `GalaxyBudsClient` | `SonyHeadphonesClient` | `based-connect` / `bosectl` |

## 2. 已实机验证的协议细节

### 2.1 Apple / Beats
- **BLE 广播（Proximity Pairing）**：Company ID `0x004C`、Type `0x07`、长度 `0x19`（27 字节）。
  - `[3..5)` 为 Model ID：如 AirPods 2 为 `0x0F20`，AirPods 4 为 `0x1920`，AirPods 4 (ANC) 为 `0x1B20`，Beats Studio Pro 为 `0x1720`。
  - `[6]` 为 10% 精度电量 nibble，`[7]` 含盒电量与充电标志。
  - `[8]` 开合盖字节（AirPods 2 实机校准）：`bit3 == 0` 为开盖、`bit3 == 1` 为合盖，低 3 位（`& 0x07`）为事件计数；仅在至少一只耳机在盒（盒电量有效或 `status_byte & 0x14 != 0`）时有效，戴耳离盒态不判开盖。
  - Beats Studio Pro 实测 `[12]` 为 1% 精度单电量（低 7 位百分比，bit7 为充电标志），`[15..18)` 为当前已连接主机的蓝牙地址尾 3 字节。
- **macOS 上的降噪控制与系统状态融合**：
  - 在 Windows / Linux 下可直接连接 L2CAP PSM `0x1001` 走 `aap.rs` 帧格式。
  - 在 macOS 上系统会拦截用户态直连 L2CAP `0x1001`（返回 `kIOReturnError`），同时 `IOBluetoothDevice.setListeningMode:` 仅修改本地字段不会下发耳机。
  - LidPop 在 `AppleNativeControlBridge.swift` 中通过扫描匹配 MAC 的 CoreAudio `:output` / `:input` 端点及其控制列表，直接读写公开属性选择器 `'lstm'`（`1=关闭 / 2=降噪 / 3=通透 / 4=自适应`），写入后等待 150ms 回读校验，已在 Beats Studio Pro 真机跑通。
  - macOS 上已连接时以系统原生状态（1% 精度电量、入耳状态、`'lstm'` 降噪模式）和蓝牙 `productId` 能力表为真源，同时通过 `IOPSCopyPowerSourcesByType` 拿到精确 CoreBluetooth UUID 完成绑定，并由 `AccessoryPowerMonitor` 监听系统外设电源 Darwin 通知刷新状态。

### 2.2 Xiaomi / Redmi（Redmi Buds 5 Pro 实测）
- **多广播源聚合**：同一副耳机在 macOS 上会同时出现多个 `peripheral_id`：带有 `0xFF00` 载荷的广播内含经典蓝牙真实 MAC（去首字节后 6 字节倒序），带 `0x038F` 的载荷包含左/右/盒电量和当前连接主机 MAC 尾号（倒序），同时三者均发 Service Data `0xFD2D`。
- **聚合策略**：使用 `0xFD2D[6..12]` 作为稳定设备指纹把多个 `peripheral_id` 聚合为同一设备，并优先采信 `0x038F` 主电量源，避免副广播源缓存引起充电状态闪烁。注意 `0x038F` 的电量顺序是「左 / 右 / 盒」，而 `0xFD2D` 是「右 / 左 / 盒」。
- **RFCOMM 控制（RCSP）**：
  - 连接 SDP 服务 `xiaoai`（UUID `0000fd2d-0000-1000-8000-00805f9b34fb`，通道 24）。
  - 帧格式：`[FE DC BA] [Ctrl] [Opcode] [ParamLen:2B BE] ... [EF]`。
  - 建连后通过 `0x50` / `0x51` 完成双向四步 SAFER+ 挑战鉴权，随后通过 `0xF2` (`CommonConfig` TLV `type=11`) 切换关闭 / 降噪 / 通透。
  - 耳机主动上报 `0x0E` 电量与 `0xF4` 降噪状态时，需回 10 字节 ACK 帧，否则设备会周期性重发。
  - 注意：部分双设备连接场景下耳机同时连着手机时通道 24 可能被占满导致超时，单连 Mac 时可正常打开与控制。

## 3. 待适配生态摘要（设计约束）
- **Huawei**：标准 SPP 通道，帧头 `0x5A` + CRC16/XMODEM 校验，TLV 参数，无强制鉴权。
- **Samsung**：`0xFD ... 0xDD` 帧，CRC16/XMODEM 校验，RFCOMM 粘包需按帧头长度切分。
- **Sony**：`0x3E ... 0x3C` 帧带 `0x3D` 字节转义，**必须先根据 SDP UUID 区分 v1 与 v2** 再发送初始化握手，避免向老设备发 v2 握手导致异常关机。
- **Bose**：BMAP 协议，连续 0~10 降噪等级与多种自定义预设，映射为统一模型中的 `AncMode::Custom(String)` 与 `LevelControlSpec::Continuous`。
