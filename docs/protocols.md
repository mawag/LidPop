# 蓝牙耳机互操作协议参考

这篇文档整理了 LidPop 在设计统一设备模型时调研的六大耳机生态通信方式。其中 Apple/Beats 与 Xiaomi/Redmi 已在本项目完成实机验证，其余厂商整理自开源社区公开的互操作协议资料，用于约束统一模型设计。

## 1. 六大生态横向对比

| 维度 | Apple / Beats | Xiaomi / Redmi | Huawei | Samsung | Sony | Bose |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **BLE 广播** | Company ID `0x004C`，Type `0x07` | Service Data `0xFD2D` + `0x038F` + `0xFF00`（含经典蓝牙 MAC） | 无统一公开开盖广播 | 有 BLE 广播 | 无公开开盖广播资料 | 无公开开盖广播资料 |
| **控制通道** | Classic **L2CAP**（PSM `0x1001`） | Classic **RFCOMM** | Classic **RFCOMM / SPP** | Classic **RFCOMM** | Classic **RFCOMM** | Classic **RFCOMM**（部分新款支持 GATT） |
| **服务标识** | PSM `0x1001` | SDP 三级回退：`0xFD2D` → 小爱 SPP `00001101-...-008584d01810` → 标准 SPP `0x1101`（兜底通道 24） | 标准 SPP `0x1101`（常见通道 1 / 16） | `GEARMANAGER`（`2e73a4ad-...`，常见通道 27） | v1 `96CC203E-...` / v2 `956C7B26-...` | 常见通道 2 / 8 |
| **帧封装** | `04 00 04 00` 头 + 定长命令 | `FE DC BA ... EF` | `5A <len> 00 <cmd> <TLV> <crc>` | `FD ... DD` | `3E ... 3C`（带转义） | `[Block][Func][Flags][Len][Payload]` |
| **鉴权** | 握手后即可通信 | Bluetooth E21 (SAFER+) 双向挑战 | 无强制鉴权 | 无强制鉴权 | v2 需初始化握手 + 逐帧 ACK | 部分型号需先查询 Product Info |
| **降噪形态** | 离散模式（Off / ANC / 通透 / 自适应） | 主模式 + 离散档位 + 自适应子开关 | 模式 + 离散档位 | Off / ANC / 环境音多档 | 环境音 0~20 连续强度 + 人声聚焦 | 老款离散 / 新款 0~10 连续 + 预设 |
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

### 2.2 Xiaomi / Redmi（通用 RCSP，Redmi Buds 5 Pro 实测）
- **多广播源聚合与设备识别**：
  - 同一副耳机在 macOS 上会同时出现多个 `peripheral_id`：带有 `0xFF00` 载荷的广播内含经典蓝牙真实 MAC（去首字节后 6 字节倒序），带 `0x038F` 的载荷包含左/右/盒电量和当前连接主机 MAC 尾号（倒序），同时发 Service Data `0xFD2D`。
  - **稳定指纹与主副源策略**：macOS 24B `0xFD2D` 载荷不含首 2B UUID，使用 `0xFD2D[6..11]`（5 字节设备标识，剔除 `b[5]` 配对位与 `b[11]` 发射功率）聚合多广播源；`0xFD2D[4]` 为 TWS 状态位掩码（`bit2` 出盒、`bit1` 开盖，仅在盒内时输出开合盖状态），`0xFD2D[15]` 为事件计数。电量优先采信 `0x038F` 主源（`m[0] ∈ {0x16, 0x17}`、`m[1] == 0x01`，`m[4]` 为状态位，`m[5..8]` 为左/右/盒电量），而 `0xFD2D[12..15]` 顺序为「右 / 左 / 盒」。
  - **标准协议范围与方言隔离**：标准 RCSP 覆盖主力 `VID=0x2717`（排除非通用方言 `PID`）与紫米芯片标准机型 `L76`（`VID=0x5A4D`, `PID=0xEA0E..=0xEA10`）；非通用子方言（`JLS18`、`JieLi Anbei`、`OneMore Air2s`、`ZiMi` 老款、`JieLi AI2000`）仅做广播识别或直接隔离，不发起标准 RCSP 控制会话。
- **控制通道与传输层（RCSP）**：
  - 经典蓝牙 RFCOMM 采用三级 SDP 回退链：`0000fd2d-0000-1000-8000-00805f9b34fb`（兼容短格式 `0xFD2D`） → 小爱 SPP `00001101-0000-1000-8000-008584d01810` → 标准 SPP `00001101-0000-1000-8000-00805f9b34fb`（兼容短格式 `0x1101`） → 兜底通道 24。
  - 双设备连接场景下手机占用 RFCOMM 时可能超时，备用方案为 BLE GATT 服务 `0000AF00`（主写/通知特征 `AF05`/`AF06`，服务发现同时检出 `AF07`/`AF08` 时切换备用特征组）。
  - 帧格式：`[FE DC BA] [Ctrl] [Opcode] [ParamLen:2B BE] ... [EF]`；`0x02 / 0x08 / 0x09 / 0x0E` 使用 1 字节 `type` TLV，`0xF2 / 0xF3 / 0xF4` 使用 2 字节大端 `type` TLV（`len == 255` 仅扩展键 `52` 按 `5 + ext_len` 跳过）。
- **鉴权、初始同步与核心指令**：
  - 建连后先通过 `0x50` / `0x51` 完成双向四步 SAFER+（Bluetooth E21）挑战鉴权，就绪后立即下发 `0x02`（设备信息/电量/VID-PID）、`0xF3`（批量读取配置 ID `11 / 12 / 37`）与 `0x09`（运行态信息）同步状态。
  - **降噪与档位**：切主模式优先发 `0x08 [0x02, 0x04, mode]`（`0=关, 1=降噪, 2=通透`），避免覆盖原有档位或自适应状态；调离散档位发 `0xF2` 配置 ID `11` `(state, level)`（降噪 `0=均衡 / 1=轻度 / 2=深度 / 4=抗风噪 / 5=超深度`）。
  - **自适应降噪**：归属「降噪」模式下的子开关 `auto_noise`；新代机型走独立配置 ID `37 (0x0025)`（收到成功 ACK 后本地同步并补发 `0xF3 [00 25]` 回查确认），仅少数老机型（`K73 / K73a / L76 / L77 / L77s`）使用 ID `11` `(0x01, 0x03)`。
  - **在盒/入耳与佩戴检测开关**：配置 ID `12 (0x000C)` 为只读左/右耳独立入耳与在盒位（`bit3` 左入耳、`bit2` 右入耳、`bit1` 左在盒、`bit0` 右在盒）；佩戴检测开关写入走 `0x08 [0x02, 0x06, 0x00 开 / 0x01 关]`，读取走 `0x09` 外层 `type=0x0A` 与 `0xF4` 配置 ID `126 (subCmd=0)`（`0x09 type=5 -> 0x06` 仅作兼容兜底）。
  - **被动应答**：收到带需应答标志（`ctrl & 0x40 != 0`）的 `0x07`（EDR 状态）、`0x0E`（设备状态上报）与 `0xF4`（配置通知）时回复 10 字节空载荷 ACK，防止设备周期性重传。

## 3. 待适配生态摘要（设计约束）
- **Huawei**：标准 SPP 通道，帧头 `0x5A` + CRC16/XMODEM 校验，TLV 参数，无强制鉴权。
- **Samsung**：`0xFD ... 0xDD` 帧，CRC16/XMODEM 校验，RFCOMM 粘包需按帧头长度切分。
- **Sony**：`0x3E ... 0x3C` 帧带 `0x3D` 字节转义，**必须先根据 SDP UUID 区分 v1 与 v2** 再发送初始化握手，避免向老设备发 v2 握手导致异常关机。
- **Bose**：BMAP 协议，连续 0~10 降噪等级与多种自定义预设，映射为统一模型中的 `AncMode::Custom(String)` 与 `LevelControlSpec::Continuous`。
