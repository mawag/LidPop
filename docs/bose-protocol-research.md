# Bose 蓝牙耳机无线协议调研与适配方案

> 调研日期：2026-12-11
> 适用范围：LidPop 后续 Bose 品牌驱动（`lidpop-core` Sans-I/O 协议层 + macOS `HalBridge`）的架构设计与真机验证基线。

## 1. 核心结论

1. **统一协议族，三代降噪方言**：Bose 从老款 QC35 到最新的 QC Ultra Headphones / Earbuds (2nd Gen)、Ultra Open Earbuds，均使用同一套私有二进制协议 **BMAP（Bose Messaging and Protocol）**。但降噪控制按年代分化为三套方言：**ANR（离散档位）→ CNC（0~10 连续值）→ AudioModes（模式预设 + 自定义槽位）**。
2. **无需云端账号与鉴权即可完成核心控制**：Bose 在新款设备上将部分 `SET (0x00)` 写操作锁在云端 ECDH 鉴权之后，但社区通过 HCI 抓包与全操作符探测证实，**`GET (0x01)`、`SETGET (0x02)` 和 `START (0x05)` 在设置与音频模式功能块上均免鉴权**。这足以覆盖型号识别、单/分体电量读取、降噪模式切换、CNC 档位、EQ 与空间音频控制。
3. **传输层双轨并行（Classic RFCOMM 为主，新款支持 BLE GATT）**：
   - 全系（含老款）均支持 **Classic Bluetooth RFCOMM**（常见通道 2 / 8 或标准 SPP / 私有 UUID），是当前社区最成熟、覆盖最广的路线。
   - 新款（如 QC Ultra 系列）同时在 **BLE GATT 服务 `0xFEBE`** 上承载相同的 BMAP 帧，可作为 macOS/跨平台避开 RFCOMM 独占锁死问题的备选通道。
4. **BLE 无连接广播能力有限（对 LidPop 弹窗的关键影响）**：与 Apple (`0x004C`) 和 Xiaomi (`0x038F` / `0xFD2D`) 不同，Bose **没有公开的未加密 BLE 广播电量/开盖协议**。BLE 扫描阶段可通过 Service UUID `0xFEBE`、Manufacturer Company ID `0x009E`、`LE-` 名称前缀或 Google Fast Pair (`0xFE2C`) 完成无视改名的设备发现，但**真实型号、左/右/盒分体电量和降噪状态必须在建连后通过 BMAP 通道读取**。

---

## 2. GitHub 与社区可参考项目分析

按参考价值与与 LidPop 技术栈（Rust + macOS Swift）的契合度排序如下：

| 项目 | 语言 / 平台 | 许可证 | 传输层 | 核心参考价值 |
| :--- | :--- | :--- | :--- | :--- |
| **[aaronsb/bosectl](https://github.com/aaronsb/bosectl)**（含 Rust crate `bose-bmap` 与 [bosectl-qt](https://github.com/aaronsb/bosectl-qt)） | Rust / Python / C++（Linux & macOS） | MIT | RFCOMM | **首选核心参考**。分层架构清晰（`Protocol → Transport → Device Config → Connection`），内置 38 款 BMAP 产品目录（PID / 代号 / USB ID）、`NOTES.md` 协议文档与抓包 fixtures；实机验证覆盖 QC Ultra 2 头戴/耳塞、QC Headphones、QC45、QC35/35 II、NC700、QC Earbuds、Ultra Open。 |
| **[JimmyCalhoun/ANChor](https://github.com/JimmyCalhoun/ANChor)** | Swift（macOS 13+） | MIT | RFCOMM (Ch 2) | **macOS 原生集成首选参考**。纯 Swift + `IOBluetooth` 菜单栏应用，实测 QC Ultra Earbuds 2nd Gen，实现了左/右/盒分体电量与 Quiet/Aware 切换，并明确记录了 macOS RFCOMM 异常断连锁死问题。 |
| **[depau/bosectl-android](https://github.com/depau/bosectl-android)** | Kotlin（Android） | GPL-3.0 | RFCOMM | **TWS 分体耳塞细节修正参考**。基于 `bosectl` 并在 QC Ultra Earbuds 2nd Gen（固件 `8.4.8`）真机校对，补齐了左/右/盒分体电量、入耳检测、触控快捷方式与 `docs/PROTOCOL.md`。*注：GPL-3.0，仅参考公开协议事实，不复刻代码。* |
| **[silverpoetry/HyperEars](https://github.com/silverpoetry/HyperEars/blob/main/docs/bose-bmap-protocol.md)** | Kotlin / Docs（Android） | 开源文档参考 | RFCOMM | **工程容错与家族外推参考**。`docs/bose-bmap-protocol.md` 系统总结了多候选 RFCOMM 端点探测顺序、2.5 秒握手防假连策略，以及未知型号通过只读 `STATUS` 响应动态升级控制能力画像的机制。 |
| **[NerdySouth/bozo](https://github.com/NerdySouth/bozo)** | Rust | 开源 | **BLE GATT** | **BLE 走 BMAP 的关键参考**。逆向自 Bose Music Android v12.1.6，实测 QC Ultra Headphones Gen 1，证明新款可直接通过 BLE GATT 跑 BMAP（含 `docs/BMAP.md`），便于后续评估与 LidPop 现有 `btleplug` 栈整合。 |
| **[Denton-L/based-connect](https://github.com/Denton-L/based-connect)** 与 **[airvzxf/bose-connect-app-linux](https://github.com/airvzxf/bose-connect-app-linux)**（`audiovek`） | C / Rust（Linux） | GPL-3.0 / AGPL-3.0 | RFCOMM | **老款 Bose Connect 系基石**。覆盖 QC35 / QC35 II 及 SoundLink 音箱；后者为 Rust 重写，采用 transport-agnostic IO trait 与 round-trip 测试，结构与 LidPop Sans-I/O 思路相近。*注：AGPL/GPL，仅提取协议事实。* |
| **[docentYT/Bose-QuietComfort-Ultra-Protocol](https://github.com/docentYT/Bose-QuietComfort-Ultra-Protocol)** 与 **[DavidVentura/Bose_QC35_Android](https://blog.davidv.dev/posts/reverse-engineering-the-bose-qc35-bluetooth-protocol/)** | 文档 / Kotlin | 开源 | RFCOMM | 早期协议逆向原始笔记与报文解析案例，适合用于交叉核对帧边界与粘包行为。 |
| **[TinkeringDao/biquadctl](https://github.com/TinkeringDao/biquadctl)** / **ANCBuddy** | macOS | 开源 / 闭源 | RFCOMM / BLE GATT | `biquadctl` 给出了 `[31.6]`（`AudioModes.ModeItem`）含 ActiveSense 的字节布局参考；闭源工具 `ANCBuddy` 侧面证实了 macOS 上以 `0xFEBE` + `0x009E` 过滤发现并经 GATT 写入 BMAP 的可行性。 |

> **许可证合规提示**：LidPop 编写 `bose.rs` 驱动时，对 GPL-3.0 / AGPL-3.0 仓库（`depau/bosectl-android`、`based-connect`、`bose-connect-app-linux`）严格遵循「只读协议规范与字节定义、独立净室实现」，不复制其源码。

---

## 3. Bose 无线蓝牙协议技术拆解

### 3.1 BLE 发现、品牌识别与广播局限

- **权威标识（不依赖蓝牙名称）**：
  - **BLE Service UUID**：`0xFEBE`（Bluetooth SIG 正式分配给 Bose Corporation 的 16-bit 成员 UUID）。
  - **Manufacturer Company ID**：`0x009E`（Bose Corporation，可作为二次校验条件）。
  - **Google Fast Pair**：部分新款耳塞（如 Ultra Open Earbuds 2nd Gen 等）支持 `0xFE2C` Fast Pair 广播（用于 Android 快速配对）。
  - **弱启发特征**：部分 Bose 设备 BLE 广播名保留 `LE-` 前缀，但用户改名后不可靠，仅可作兜底提示。
- **广播数据局限**：
  - 社区目前未发现 Bose 在未加密 BLE 广播中暴露精准电量或充电盒开合盖标志。
  - 因此，Bose 在 LidPop 中的 BLE 扫描角色主要是**识别品牌与近场出现**；完整设备信息需靠控制通道获取。

### 3.2 传输层连接与端点探测

#### 路径 A：Classic Bluetooth RFCOMM（推荐作为首期主通道）
不同年代与型号暴露的 RFCOMM 通道号和 SDP UUID 并不统一。参考 `HyperEars` 与 `bosectl` 的实机经验，建议按以下顺序探测候选端点：

1. **RFCOMM Channel 8**（QC35 / QC35 II 及部分 QC Headphones `prince`）；
2. **标准 SPP UUID**（`00001101-0000-1000-8000-00805f9b34fb`）；
3. **公共 accessory-side UUID**（`00000000-deca-fade-deca-deafdecacaff`）——**仅作传输候选，不可用来判定设备属于 Bose**；
4. **RFCOMM Channel 2**（QC Ultra Headphones / Earbuds 等较新 BMAP 机型）。

**关键工程防坑点**：
- **防假连（Handshake Verification）**：RFCOMM `connect()` 成功并不代表连上了真正的 BMAP 端点（部分 UUID 可建连但静默无响应）。每个候选端点必须在 **2.5 秒**内对初始化/产品 ID 查询返回合法 BMAP 帧，否则立即关闭 Socket 并切到下一个候选。
- **通道独占**：同一时刻只能有一个客户端占用 RFCOMM 通道；如果手机/本机官方 Bose App 正在连接，桌面端可能建连失败或超时。
- **macOS `IOBluetooth` 锁死问题**：据 `ANChor` 在 macOS 13+ 的实测，若进程崩溃或未正常关闭 RFCOMM 通道，系统蓝牙侧可能残留通道锁死，导致后续一直停在 `Connecting...`，需要用户在系统设置断开重连耳机。因此驱动层必须保证退出、休眠和超时路径都能显式关闭通道，且优先采用「按需建连或低频保活 + 快速释放」策略。

#### 路径 B：BLE GATT（新款备选通道）
- `bozo` 与 `ANCBuddy` 证实新款 QC Ultra 系列可通过 BLE GATT 服务 `0xFEBE` 直接收发 BMAP 帧。
- **优劣权衡**：BLE GATT 可复用 Rust 侧 `btleplug`，跨平台统一且不易触发 macOS Classic RFCOMM 锁死；但老款机型不支持，且具体 Write / Notify Characteristic UUID 需结合实机扫描或 `bozo` 源码二次核实，适合作为二期增强通道。

### 3.3 BMAP 帧格式与操作符

BMAP 帧直接承载于字节流上，**无校验和（Checksum）**，通用结构如下：

```text
+----------------+-------------+------------------+----------------+------------------+
| Function Block | Function ID | Flags / Operator | Payload Length | Payload (N bytes)|
|    (1 byte)    |  (1 byte)   |     (1 byte)     |    (1 byte)    |   (0..255 bytes) |
+----------------+-------------+------------------+----------------+------------------+
```

- **粘包与拆包**：单次 RFCOMM 读取可能包含多条连续 BMAP 帧（例如请求设备状态时，耳机一次性在一个底层包里连发 6 条 BMAP 帧），也可能出现半帧。解析器必须维护缓冲区，严格按 `frame_len = 4 + buf[3]` 循环切帧。
- **操作符定义（`Flags` 低 4 位）**：

| 值 | 名称 | 含义与鉴权特性 |
| :--- | :--- | :--- |
| `0x00` | `SET` | 写入（新款设备上大量功能块被云端 ECDH 鉴权拦截） |
| `0x01` | `GET` | 只读查询（免鉴权） |
| `0x02` | `SETGET` | 写入并返回新状态（**在 Settings / AudioModes 块上免鉴权，核心控制手段**） |
| `0x03` | `STATUS` | 状态回报或耳机主动推送 |
| `0x04` | `ERROR` | 错误响应 |
| `0x05` | `START` | 触发动作，如切换音频模式（**免鉴权**） |
| `0x06` | `RESULT` | 动作执行结果 |
| `0x07` | `PROCESSING` | 异步处理中 / 确认 |

### 3.4 核心功能块与关键指令

#### 1. 初始化与型号识别（Function Block `0x00` — ProductInfo）
- **握手初始化**：`TX: [0x00, 0x01, 0x01, 0x00]`（`GET [0.1]`）
  - QC35 / QC35 II 必须先发此帧才会响应后续任何命令；新款设备将其视为常规只读查询，因此可统一作为建连首帧。
- **读取产品 ID**：`TX: [0x00, 0x03, 0x01, 0x00]`（`GET [0.3]`）
  - 返回 `ProductIdVariants`，这是确认设备具体型号与形态（头戴 vs TWS）的**唯一可靠依据**，不受用户改名影响。
- **读取固件版本**：`TX: [0x00, 0x05, 0x01, 0x00]`（`GET [0.5]`）

#### 2. 电量读取（Function Block `0x02` — Status）
- **查询电量**：`TX: [0x02, 0x02, 0x01, 0x00]`（`GET [2.2]`）
  - **头戴式**：响应 `STATUS` payload 含整机百分比（0~100）。
  - **TWS 分体耳塞**（如 QC Ultra Earbuds 2nd Gen）：响应包含左耳、右耳、充电盒组件字段（具体多字节偏移与充电标志位在落代码前需结合真机抓包或 `bosectl-android` 的 `PROTOCOL.md` 逐字节校验）。

#### 3. 降噪控制三代方言
确认 Product ID 后，按设备所属代际路由到对应控制方言；若遇到未登记的新 PID，可按 `HyperEars` 的做法依次发只读 `GET` 探测 `AudioModes → CNC → ANR`，谁返回合法 `STATUS` 就启用哪套能力：

1. **第一代：ANR 离散控制（QC35 / QC35 II）**
   - 地址：`[0x01, 0x06]`，使用 `SETGET (0x02)`，1 字节载荷表示 `High / Wind (Low) / Off`。
2. **第二代：CNC 连续控制（NC 700 / QC Earbuds 1）**
   - 地址：Block `0x01`（如 `[0x01, 0x05]`），直接通过 `SETGET` 读写 `0..=10` 连续降噪等级（`0` = 最大降噪，`10` = 最大通透）。
3. **第三代：AudioModes 模式体系（QC45 / QC Headphones / QC Ultra 全系 / Ultra Open）**
   - Block `0x1F`（十进制 `31`）：
     - **`[31.3]`（`0x1F, 0x03`）当前模式读写**：
       - 读取：`GET [0x1F, 0x03, 0x01, 0x00]`
       - 切换：`START [0x1F, 0x03, 0x05, 0x02, mode_idx, announce_flag]`（例如 `0 = Quiet`，`1 = Aware`）
       - 成功响应：`RESULT [0x1F, 0x03, 0x06, 0x01, new_mode_idx]`
     - **`[31.6]`（`0x1F, 0x06`）ModeItem 模式配置**：
       - 包含自定义槽位内的 CNC 0~10 档位、Wind Block、ActiveSense 动态降噪与空间音频（Off / Still / Motion）字段。

#### 4. 已知固件怪癖（Quirks）
- **内置预设只读**：在 QC Ultra / QC Headphones 上，内置的 `Quiet` 和 `Aware` 预设受固件保护，修改 CNC 滑块、空间音频或 Wind Block 仅在自定义模式槽位中生效，直接对内置模式写入会返回 `ERROR`。
- **ANC 与 Wind Block 联动约束**：据 `bosectl-qt` 实测，ANC 总开关关闭时 CNC 滑块无听感变化；Wind Block 开启时会旁路 CNC DSP。
- **两态机型的“关闭”选项**：仅支持 Quiet / Aware 两态的 AudioModes 机型在协议层没有独立的 `Off` 模式，UI 不应暴露或下发 `AncMode::Off`。
- **耳塞音量与 Wind Block 差异**：QC Ultra Earbuds 2nd Gen 音量走 AVRCP Absolute Volume（无独立 BMAP 音量寄存器），且固件拒绝写入 Wind Block。

### 3.5 已知产品目录（Product ID 与控制画像）

以下 PID 与代号汇总自 `bosectl`、`ANChor` 与 `HyperEars` 公开目录：

| 产品名称 | 代号 | Product ID | 形态 | 控制方言 / 核心能力 | 社区实机验证状态 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| QuietComfort 35 | `wolfcastle` | `0x400C` | 头戴 | ANR（高 / 风噪 / 关闭） | 已验证 |
| QuietComfort 35 II | `baywolf` | `0x4020` | 头戴 | ANR（高 / 风噪 / 关闭）+ 按键重映射 | 已验证 |
| Noise Cancelling Headphones 700 | `goodyear` | `0x4024` | 头戴 | CNC 0~10 | 已验证 |
| QuietComfort Earbuds (1st Gen) | `lando` | — | TWS | CNC 0~10 + 4 固定模式 + EQ | 已验证 |
| QuietComfort 45 | `duran` | `0x4039` | 头戴 | AudioModes（Quiet / Aware + 2 自定义槽）+ EQ | 已验证 |
| QuietComfort Earbuds II | `smalls` | `0x4064` | TWS | AudioModes | 待补实机配置 |
| QuietComfort Ultra Headphones (1st Gen) | `lonestarr` | `0x4066` | 头戴 | AudioModes + CNC 0~10 + 空间音频 | 已验证（含 BLE GATT） |
| Ultra Open Earbuds | `serena` | `0x4068` | 开放式 TWS | 无降噪，仅模式切换 + EQ | 部分验证 |
| QuietComfort Ultra Earbuds (1st Gen) | `scotty` | `0x4072` | TWS | AudioModes + CNC + 分体电量 | 同代兼容 |
| QuietComfort Headphones (2023) | `prince` | `0x4075` | 头戴 | AudioModes + CNC + Wind Block + EQ | 已验证 |
| QuietComfort Ultra Earbuds (2nd Gen) | `edith` | `0x4062` | TWS | AudioModes + CNC 0~10 + 分体电量 + 入耳检测 | 已验证（macOS / Android） |
| QuietComfort Ultra Headphones (2nd Gen) | `wolverine` | `0x4082` | 头戴 | AudioModes + CNC 0~10 + 7 自定义槽 + 空间音频 | 已验证 |

---

## 4. 面向 LidPop 的适配方案设计

结合 LidPop 现有的「纯 Rust Sans-I/O 驱动（`lidpop-core`）+ macOS `HalBridge`」架构，推荐如下落地方案：

### 4.1 Rust 协议层拆分（`crates/lidpop-core/src/driver/`）
- 新增 `bmap.rs`：纯帧编解码器（`BmapFrame { block, func, op, payload }`）、流式粘包/拆包 `BmapDecoder`、三代方言编码/解码器（ANR / CNC / AudioModes）及 PID 静态配置表。
- 新增 `bose.rs`：
  - **`BoseDriver: AdvertisementParser`**：匹配 Service UUID `0xFEBE` 或 Company ID `0x009E`，提取基础设备身份与 RSSI，设置 `has_lid_event = false`。
  - **`BoseBmapSession: ControlSession`**：
    - `on_open()`：下发 `GET [0x00, 0x01]` 握手，随后查询 `GET [0x00, 0x03]`（PID）与 `GET [0x02, 0x02]`（电量）。
    - `on_bytes()`：经 `BmapDecoder` 拆帧，识别 PID 后确定 `FormFactor` 与 `NoiseControlCapability`（未知 PID 走只读探针回退），推送 `StateChanged` 与 `Ready`。
    - `command(DeviceCommand)`：按已确认的方言分发 `SetNoiseMode` / `RefreshBattery`；对不支持 `AncMode::Off` 的 AudioModes 机型返回 `DriverError::Unsupported`。
- 在 `DriverRegistry::with_builtins()` 注册 `BoseDriver`，在 `create_session("bose", _)` 返回 `BoseBmapSession`。

### 4.2 统一模型（`model.rs`）与 `HalBridge` 适配建议
1. **能力映射（无需改动 UI 品牌逻辑）**：
   - **ANR 机型**：`AncMode::Off`、`AncMode::NoiseCancellation`（`LevelControlSpec::Discrete { labels: ["高", "抗风噪"] }`）。
   - **CNC 机型**：`AncMode::Off`、`AncMode::NoiseCancellation`（`LevelControlSpec::Continuous { min: 0, max: 10, step: 1 }`）、`AncMode::Transparency`。
   - **AudioModes 机型**：`AncMode::NoiseCancellation`（Quiet）、`AncMode::Transparency`（Aware）、`AncMode::Custom(String)`（如 Immersion、自定义槽位）；是否带 `Continuous` 滑块由 PID 画像决定。
2. **`HalBridge` 多端点探测增强**：
   - 目前 `TransportKind::Rfcomm` 仅携带单一 `(service_uuid, fallback_channel)`。Bose 存在 Ch 8 / SPP / `deca-fade` / Ch 2 多种端点，建议扩展为「候选端点列表 + 首包握手超时（2.5s）」机制，只有 `ControlSession` 收到有效握手响应后才确认通道可用。
   - 在 macOS `IOBluetooth` 桥接层补齐异常退出、休眠唤醒与超时场景下的强制 `closeChannel()`，避免触发 `ANChor` 报告的 RFCOMM 通道锁死。
3. **交互与近场弹窗策略**：
   - 已连接本机的 Bose 设备，沿用 LidPop 现有的 `ensure_control_session_quietly` 静默建链拉取初始电量与降噪态。
   - 切换降噪时继续复用现有的 `PendingNoiseSwitch` 防抖窗口，屏蔽耳机硬件切换过程中的过渡态 `STATUS` 推送。

### 4.3 分阶段实施与真机验证清单

1. **阶段一（离线纯 Rust 骨架 + 单元测试）**：
   - 实现 `bmap.rs` 与 `bose.rs`，基于 `bosectl` 公开协议规范构造 QC35（ANR）、NC700（CNC）、QC Ultra（AudioModes）的十六进制回放 fixture，在无真机条件下跑通 `cargo test`。
2. **阶段二（真机抓包与字段校准）**：
   - 在手头或社区贡献的 Bose 真机上运行：
     - `./target/debug/lidpop-cli scan --vendor all --duration 40 --record /tmp/bose.jsonl`（确认 `0xFEBE` / `0x009E` 实际广播内容及是否带经典 MAC 线索）；
     - `./scripts/run-probe-app.sh list --sdp-refresh "Bose"`（确认 macOS 下各型号实际暴露的 SDP UUID 与 RFCOMM Channel）。
   - 重点核验两项细节：**TWS 分体耳塞 `[0x02, 0x02]` 的左/右/盒电量与充电标志字节偏移**，以及 **macOS 反复断开/重连时 RFCOMM 通道稳定性**。
3. **阶段三（可选评估：BLE GATT 通道）**：
   - 针对 QC Ultra 等支持 `0xFEBE` GATT 的新款，抓取其 Write / Notify Characteristic UUID，评估在 `btleplug` 上直连 BLE GATT 承载 BMAP，以彻底消除 Classic RFCOMM 独占冲突。
