# 未配对设备靠近 / 配对模式弹窗引导：调研与方案设计（v2）

> 文档状态：research/draft（待 Phase 0 真机验证门控，尚未进入开发排期）
> 调研日期：2026-12-22（v2：已合入双路独立复审修订）
> 适用范围：LidPop（macOS 原生壳 + `lidpop-core` Rust 核心引擎）
> 目标：针对**主动进入配对模式且处于极近场**的未配对蓝牙耳机放行弹窗，引导用户完成配对；评估业内现状、macOS 系统与 `IOBluetoothDevicePair` 能力边界，并给出区分苹果、小米及其他蓝牙设备的差异化落地方案。

---

## 1. 核心结论与方案定调

1. **业内现状**：macOS 原生不提供 iPhone 式的未配对耳机靠近弹窗（苹果依赖同账号 iCloud MagicPairing 静默同步，未配对设备仍引导至系统设置手动配对）[Apple Support](https://support.apple.com/en-us/118576)；欧盟 DMA 推动的第三方 *Accessory Proximity-Triggered Pairing*（iOS 26.2 / 26.3）目前仅限 iOS/iPadOS，未覆盖 macOS [Apple DMA Report](https://www.apple.com/legal/dma/NCS-March-2026.pdf)。市面上第三方 macOS 工具（AirBuddy 3、ToothFairy、blueutil 等）尚无成熟实现「未配对极近场弹窗 + 应用内一键配对」的产品，核心瓶颈在于 CoreBluetooth 隐藏真实 MAC（RPA 轮转）、无系统级跨生态配对 API，以及公共场所防误弹/防刷屏门槛高。
2. **`IOBluetoothDevicePair` 可行性**：**有条件可行，推荐采用「应用内一键配对（`IOBluetoothDevicePair`）+ 系统蓝牙设置深度链接兜底」双轨方案，且 V1 默认关闭（Opt-in 实验性开关）**。LidPop 当前为非沙盒（Developer ID）分发且已在 `Info.plist` 声明 `NSBluetoothAlwaysUsageDescription`，具备调用 `IOBluetoothDevicePair` 的权限基础，但必须围绕以下系统与安全约束设计：
   - `IOBluetoothDevicePair` 必须依赖**经典蓝牙（BR/EDR）MAC 地址**，CoreBluetooth 无法直接提供；
   - 若目标 MAC 不在系统基带发现缓存中，直配可能超时或报 `kIOReturnNotFound` / Status `0x1f`，需在点击配对时按需触发短时 `IOBluetoothDeviceInquiry` 预热（但须区分「缓存未命中」与「耳机出厂重置导致的 Stale Link Key」）；
   - **安全底线**：严禁在 `devicePairingUserConfirmationRequest(_:numericValue:)` 中盲目调用 `replyUserConfirmation(true)`，也严禁在缺少 MAC 时仅凭 Inquiry 命中 1 台设备即自动静默配对；
   - **线程模型**：`IOBluetoothDevicePair` / `IOBluetoothDeviceInquiry` 必须运行在**独立常驻 `Thread` + 专属 `CFRunLoop`** 上，避免主 RunLoop 菜单栏追踪期饿死、死锁或超时回调 Use-After-Free。
3. **三类设备差异化策略**：
   - **小米 / Redmi 耳机（主推「真·一键直配」）**：BLE 广播内已暴露经典蓝牙 MAC（本项目已实测 `0xFF00` 倒序 MAC，社区亦验证部分机型 `0x038F` 内含 MAC）与 `0xFD2D` `b[5]` 配对位，无需前置扫描即可直接拉起 `IOBluetoothDevicePair`，配对成功后通过事件驱动状态机自动衔接现有 RCSP/RFCOMM 控制通道与电量/降噪同步。
   - **苹果 AirPods / Beats（默认引导至系统设置，保留生态完整性）**：Continuity `0x07` `payload[2] == 0x00` 可明确识别配对模式，但通过 `IOBluetoothDevicePair` 仅建立标准经典蓝牙音频连接，**不会触发 Apple 私有 MagicPairing / iCloud Keychain 跨设备同步**（且 macOS 封锁第三方直连 AACP L2CAP `0x1001`）。为避免破坏苹果用户对 iCloud 同步与查找的预期，**默认单主按钮直接引导「在系统设置中配对」**（并在用户于系统设置配对完成后由 LidPop 自动接管弹窗无缝转正），仅在 Phase 0 证实无任何生态回退时再评估是否提供高级直配选项。
   - **其他蓝牙耳机（Fast Pair / Swift Pair 强信标触发 + 受控 Inquiry 候选确认）**：
     - Google Fast Pair（`0xFE2C` 裸 3 字节 Model ID）：仅对**耳机 Model ID 白名单**放行（排除手表/追踪器/键鼠），点击配对后走按需 `IOBluetoothDeviceInquiry`（复用 `ClassicBluetoothBridge.isHeadphoneDevice(_:)` 过滤耳机 Minor 类）；仅在名称/OUI 正向关联命中时直配，否则展示候选列表由用户点选或跳转系统设置；
     - Microsoft Swift Pair（`0x0006` sub-type `0x03`）：**明确排除 `Sub-Scenario == 0x00`（LE-only，经典蓝牙不可配对）**；`0x01`（BR/EDR-only）解析主包内小端经典 MAC 走直配；`0x02`（双模 SC）走受控 Inquiry 候选确认；
     - 无信标通用耳机：**不放行自动弹窗**。

### 方案复审触发条件（Phase 0 真机验证红线）

以下任一实机验证结果不满足预期时，对应模块按降级策略切换：
- **红线 A（SSP Just Works 回调与静默性）**：若实测当前 macOS（15 Sequoia / 26 Tahoe）上 `IOBluetoothDevicePair` 对无屏耳机仍强制触发 `UserConfirmationRequest` / 系统弹窗或稳定报 `kIOReturnError`，则将全生态主按钮降级为「在系统设置中配对 + 配对完成自动接管弹窗」。
- **红线 B（Apple `0x00` 包 MAC 暴露与生态影响）**：验证新款 H2 芯片（AirPods Pro 2/3、AirPods 4）在 `0x07` 配对模式包（`payload[2]=0x00`）中是否仍含偏移 `5..10` 经典 MAC，以及直配后 iCloud 同步、`'lstm'` 降噪与 `IOPS` 电量是否存在回退。
- **红线 C（小米 `0xFD2D` `b[5]` 配对位与负样本）**：验证不同固件版本小米耳机在配对态 vs 已配对常规开盖/充电/戴耳下的 `b[5]` 位掩码；未标定机型不放行未配对弹窗。

---

## 2. 业内现状调研

### 2.1 主流操作系统原生近场配对机制

| 平台 / 协议 | 触发广播信号 | 近场门禁策略 | 应用内/系统一键配对 | 核心限制 |
| :--- | :--- | :--- | :--- | :--- |
| **Apple iOS / iPadOS**（Continuity `0x07` + 欧盟 DMA） | Company ID `0x004C`，Type `0x07`；欧盟 iOS 26.2/26.3 新增第三方近场配对规范 | 私有 RSSI 门禁（未公开具体 dBm） | **支持**（AirPods/Beats 全球；欧盟 DMA 开放第三方） | 协议私有；欧盟第三方规范仅覆盖 iOS/iPadOS，未下放 macOS ([furiousMAC](https://github.com/furiousMAC/continuity/blob/master/messages/proximity_pairing.md), [Apple DMA](https://www.apple.com/legal/dma/NCS-March-2026.pdf)) |
| **macOS 原生** | 无未配对 `0x07` 弹窗；依赖同 Apple ID 的 **iCloud MagicPairing** | 不适用（未配对不弹窗） | **不支持**未配对弹窗（需进「系统设置 → 蓝牙」手动配对） | 官方设计假定用户已在 iPhone 配对后通过 iCloud 自动同步到 Mac ([Apple Support](https://support.apple.com/en-us/118576), [MagicPairing Paper](https://www.researchgate.net/publication/343131112_MagicPairing_Apple's_take_on_securing_bluetooth_peripherals)) |
| **Google Fast Pair（GFPS, `0xFE2C`）** | Service Data `0xFE2C`；配对态播裸 3 字节 Model ID，非配对态播 Account Key Bloom Filter | 校准 `TxPower`（1m RSSI + `41 dBm`）：**0.3m 100% 触发**，1.2m ≤20%，**2.0m 0%** | **支持**（Android、ChromeOS 124+） | 需厂商向 Google 注册 Model ID 与 `secp256r1` 防伪密钥对；macOS 无原生支持 ([Fast Pair Cert](https://developers.google.com/nearby/fast-pair/fast-pair-certification-guideline), [Fast Pair Config](https://developers.google.com/nearby/fast-pair/specifications/configuration)) |
| **Microsoft Swift Pair（`0x0006`）** | 厂商段 `0x0006`，Beacon ID `0x03`，Sub-Scenario `0x00–0x02` | Windows 邻近服务结合保留字节 `0x80` 判定（未公开精确 dBm） | **支持**（Windows 10 1803+ / Windows 11） | 依赖蓝牙网卡硬件卸载（`HCI_VS_MSFT_Read_Supported_Features`）；不发主动扫描；易被伪造广播刷屏 ([Microsoft Learn](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/bluetooth-swift-pair), [InfiShark](https://infishark.com/blogs/learn/windows-ble-spam-why-windows-laptops-are-vulnerable-to-popup-floods)) |
| **小米 HyperOS / 妙享 PC 管家** | 小米手机端原生快连弹窗（支持初连线稿 + 云端动画下载） | 未公开 | 手机端**支持**；Windows 妙享 PC 管家无公开耳机未配对弹窗文档 | 手机弹窗限于小米/Redmi 机型；PC 管家官方限制小米/Redmi 笔记本，macOS 端「小米互联服务」不含耳机协议代码 ([Xiaomi UK](https://www.mi.com/uk/support/article/KA-112734/), [MiPods REA](https://github.com/JackWPP/MiPods/blob/main/research/rea/findings.md)) |

### 2.2 第三方 macOS 蓝牙/耳机工具调研

| 工具 / 项目 | 平台 | 核心能力 | 是否支持未配对近场弹窗一键配对 | 现状与原因 |
| :--- | :--- | :--- | :--- | :--- |
| **AirBuddy 3** | macOS 14+ | AirPods/Beats 邻近 HUD、小组件、电量提醒、Magic Handoff、聆听模式 | **否**（未公开支持未配对一键配对） | 主要面向已配对或 iCloud 已知设备快速切换；受限于 macOS 无公开未配对近场配对 API ([AirBuddy 3](https://airbuddy.app/)) |
| **ToothFairy** | macOS 10.13–27 | 菜单栏图标/快捷键一键连断已配对设备、强制 AAC | **否** | 明确要求设备先在系统蓝牙设置中完成配对 ([ToothFairy Manual](https://c-command.com/toothfairy/help/adding-a-device)) |
| **blueutil** | macOS CLI | 开关蓝牙、`--inquiry`、`--paired`、`--connect`、`--pair`、`--unpair` | **仅命令行**（无弹窗 UI） | 底层调用 `IOBluetoothDevicePair`，但在轮转 BLE RPA 或未进经典发现态的设备上常失败或超时 ([blueutil](https://github.com/toy/blueutil), [Issue #71](https://github.com/toy/blueutil/issues/71)) |
| **BluetoothConnector** | macOS CLI | 仅连接/断开已配对经典蓝牙设备 | **否** | 无配对流程 ([btctl README](https://github.com/martinivanco/btctl)) |
| **LibrePods / MagicPods / AirPodsDesktop / PodsBattery** | Android / Linux / Windows | 弹窗动画、电量、入耳检测、ANC（AAP/L2CAP） | **非 macOS 原生** | 均为非 macOS 平台工具；Linux 分支 `airpods-macfeel` 借助 BlueZ 实现开盖卡片与自愈配对，macOS 无法复用 ([LibrePods](https://github.com/librepods-org/librepods), [airpods-macfeel](https://github.com/B-Divyesh/airpods-macfeel)) |

### 2.3 行业防误触与防刷屏最佳实践

在咖啡厅、地铁、开放办公区，放开未配对弹窗的最大风险是**「邻居误弹」**与**「恶意 BLE 广播洪泛（如 Flipper Zero / AppleJuice / Swift Pair Spam）」**。综合 Google Fast Pair 与 Microsoft Swift Pair 规范，成熟方案需满足：
1. **配对态强门禁（Discoverable Bit Gating）**：普通开盖绝不放行未配对弹窗；仅当设备明确处于**主动配对模式**时进入判定链路 ([Fast Pair Technical Notes](https://developers.google.com/nearby/fast-pair/materials-and-technical-notes), [Microsoft Learn](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/bluetooth-swift-pair))。
2. **极近场物理距离收敛**：Google Fast Pair 认证要求 **0.3 m 内 100% 触发（≤5s）、1.2 m ≤20%、2.0 m 严格 0%（持续 ≥1 分钟）** ([Fast Pair Certification](https://developers.google.com/nearby/fast-pair/fast-pair-certification-guideline))。同时需考虑 Mac 形态差异（MacBook 合盖、桌下 Mac mini/Mac Studio 会产生 10–20 dB 衰减），采用中位数滤波 + 可调灵敏度档位。
3. **单设备冷却 + 全局防洪泛熔断**：
   - 单设备级：单次配对会话最多弹 1 次，设备离场或退出配对态后自动撤销卡片；手动关闭触发退避冷却（注意区分可稳定识别 MAC 的设备与匿名 RPA 设备，避免跨硬件误杀）；
   - 全局级：针对无鉴权广播洪泛攻击，必须设置跨设备滑动窗限流与拥挤熔断，防止攻击者轮转 Model ID 和随机地址无限刷屏。
4. **未来演进（Bluetooth Core 6.3 / Channel Sounding）**：Bluetooth Core 6.3（2026-06）引入基于相位与 RTT 的硬件级测距 ([Bluetooth Core 6.3 解析](https://fukumi.blue/%E3%80%90%E6%9C%80%E6%96%B0%E6%8A%80%E8%A1%93%E8%A7%A3%E8%AA%AC%E3%80%91bluetooth-core-6-3%E3%81%8C%E7%99%BB%E5%A0%B4%EF%BC%81%E6%B8%AC%E8%B7%9D%E7%B2%BE%E5%BA%A6%E3%81%AE%E9%AB%98%E5%BA%A6-11049.html))，但短期内 macOS 存量机型仍以 RSSI 中位数 + 配对态门禁为主。

---

## 3. macOS 系统能力与限制深度评估

### 3.1 `IOBluetoothDevicePair` 能力与完整调用链

`IOBluetooth.framework` 提供的 `IOBluetoothDevicePair` 官方定位即为**「让应用在进程内完成蓝牙配对，无需弹出 `IOBluetoothUI` 标准面板」** ([IOBluetoothDevicePair | Apple Docs](https://developer.apple.com/documentation/iobluetooth/iobluetoothdevicepair))：

- **标准调用流程**：
  1. `IOBluetoothDevice(addressString: mac)` 构造目标设备（需经典蓝牙 BR/EDR MAC，格式如 `"aa-bb-cc-dd-ee-ff"`）；
  2. `let pair = IOBluetoothDevicePair(device: device)`；
  3. 设置 `pair.delegate = self`（实现 `IOBluetoothDevicePairDelegate`）；
  4. 在专属 RunLoop 线程上调用 `pair.start()`（返回 `IOReturn`），后续由 RunLoop 异步派发代理回调；
  5. 超时或用户取消时调用 `pair.stop()`（异步停止，不保证立即触发 `devicePairingFinished`）。
- **核心代理回调（`IOBluetoothDevicePairDelegate`，以本机 SDK `IOBluetoothDevicePair.h` 为准，核心 8 项）**：
  - 生命周期：`devicePairingStarted(_:)` → `devicePairingConnecting(_:)` → `devicePairingConnected(_:)` → `deviceSimplePairingComplete(_:status:)` → `devicePairingFinished(_:error:)`；
  - 交互确认：
    - `devicePairingUserConfirmationRequest(_:numericValue:)`：SSP **Numeric Comparison**（6 位数字核对），需由用户显式确认后调用 `replyUserConfirmation(true/false)`，**严禁盲目自动通过**；
    - `devicePairingPINCodeRequest(_:)`：传统蓝牙 2.0/2.1 PIN 码请求，直接拒绝/中止并引导系统设置（防止挂起至超时，严禁硬编码 `"0000"`）；
    - `devicePairingUserPasskeyNotification(_:passkey:)`：Passkey 展示通知。
  - 官方文档注明：`IOBluetoothDevicePair` 对双模/特定类型设备可能在内部自动执行两次底层配对 ([Apple Docs](https://developer.apple.com/documentation/iobluetooth/iobluetoothdevicepair))。

### 3.2 已知失败模式、安全红线与工程陷阱

| 限制 / 陷阱 | 具体表现与错误码 | 对 LidPop 的影响与应对 |
| :--- | :--- | :--- |
| **SSP Numeric Comparison 安全风险（P0）** | `devicePairingUserConfirmationRequest` 用于 6 位数字比对（对端宣称 `DisplayYesNo`），并非静默 Just Works；Apple Platform Security 亦指出非 MITM 配对通常需用户交互 ([Apple Platform Security](https://support.apple.com/en-mn/guide/security-pdf/sec82597d97e/web)) | **严禁无条件 `replyUserConfirmation(true)`**；收到该回调时在弹窗切入 `NumericConfirm` 态展示 6 位码由用户确认，或中止并引导系统设置；Phase 0 实测无屏耳机是否会触发该回调 |
| **RunLoop 饥饿、死锁与 UAF（P0）** | `IOBluetooth` 依赖活跃 `CFRunLoop`：在 GCD 队列上启动无回调；在主 RunLoop 启动会被菜单栏追踪模式（`NSEventTrackingRunLoopMode`）饿死；同步阻塞等待易与主线程/持锁死锁；`stop()` 异步完成前释放 delegate 会触发 `EXC_BAD_ACCESS` | 为配对/发现建立**独立常驻 `Thread` + 专属 `CFRunLoop`**；强制非主线程断言；用 `OSAllocatedUnfairLock` 一次性状态机防重复 `signal()`；保持强引用直至终态回调或清理宽限期结束 |
| **配对后多链路竞态（P0）** | `devicePairingFinished(kIOReturnSuccess)` 仅确认 Link Key 写入 `bluetoothd`，此时 A2DP/HFP 可能未连上（或耳机反向发起连接导致 `openConnection()` 撞上 `0x0b`/`0x0c`/`0x1f`），`CoreAudio` 端点、`IOPS` 电量与 RFCOMM SDP 也尚未就绪 | 放弃线性顺序调用，改为**事件驱动 + 有界重试状态机**：先查 `device.isConnected()`；监听 `kAudioHardwarePropertyDevices` 到位再切输出（并确认系统未隐式切走默认输入）；延迟重试 `syncAppleBindingsFromIops` 与 RCSP |
| **基带缓存未命中 vs Stale Link Key** | 常见错误：`kIOReturnError` (`0xe00002bc`)、`kIOReturnTimeout` (`0xe00002d6`)、`kIOReturnNotFound` (`0xe00002f0`)、Status `31` (`0x1f`) ([IOReturn.h](https://fergofrog.com/code/codebrowser/xnu/iokit/DriverKit/IOReturn.h.html), [blueutil #20](https://github.com/toy/blueutil/issues/20), [blueutil #55](https://github.com/toy/blueutil/issues/55))；耳机出厂重置后 macOS 若残留旧记录（`isPaired() == true`）也会报 `0x1f` | 若 `device.isPaired() == true` 却配对/连接失败，判定为 **Stale Link Key**，不盲目重试 Inquiry，直接引导用户在系统蓝牙中「忽略此设备」后重配；仅在未配对且报 `NotFound/Timeout` 时做 1 次按需 Inquiry 预热重试 |
| **CoreBluetooth 无法替代经典配对** | CoreBluetooth 隐藏真实 MAC，仅给随机 UUID ([bleak Docs](https://bleak.readthedocs.io/_/downloads/en/develop/pdf/))；CTKD（`CBConnectPeripheralOptionEnableTransportBridgingKey`）面向 iOS/watchOS/tvOS，macOS 社区封装普遍禁用 ([WWDC19 901](https://developer.apple.com/videos/play/wwdc2019/901/), [cbgo](https://github.com/JuulLabs-OSS/cbgo/blob/master/cmgr.m)) | 不可用 `btleplug`/CoreBluetooth 直接配对经典音频设备，必须由 Swift `HalBridge` 走 `IOBluetooth` |
| **`IOBluetoothDeviceInquiry` 时长、射频共存与死锁** | `inquiryLength` 单位为 HCI 单元（约 1.28s/单元，设为 5 实际约 6.4s）；Apple Silicon 2.4 GHz 射频共存下可能引起已连耳机 A2DP 卡顿与 Wi-Fi 抖动；官方明确警告高频调用会被节流且**严禁在回调内发 `remoteNameRequest`（死锁）** ([IOBluetoothDeviceInquiry Docs](https://developer.apple.com/documentation/iobluetooth/iobluetoothdeviceinquiry)) | 严禁后台常态 Inquiry；仅在用户点击「配对」且确有必要时按需发起，设 `inquiryLength = 4`（约 5.1s），命中即 `stop()`；复用 `ClassicBluetoothBridge.isHeadphoneDevice(_:)`（已内置 CoD Minor 耳机小类过滤） |
| **App Sandbox 与 TCC 签名稳定性** | 非沙盒仍须配置 `NSBluetoothAlwaysUsageDescription`（LidPop 已有）；Ad-hoc 重签会改变 Designated Requirement 导致 TCC 静默失效 ([blueutil #85](https://github.com/toy/blueutil/issues/85), [OneBuds](https://github.com/himanshudev28/OneBuds)) | 保持稳定签名；配对前复用 `ClassicBluetoothBridge.classicSessionState()` 检查经典会话未卡死在 `.unsupported`（见 `docs/classic-bluetooth-session-stuck.md`），并显式处理 `CBManager.authorization == .denied/.restricted` |
| **系统蓝牙设置深度链接兜底** | `x-apple.systempreferences:com.apple.BluetoothSettings` 已验证覆盖 macOS 13 Ventura 至 macOS 26 Tahoe ([MacScripter 2026](https://www.macscripter.net/t/system-settings-shortcuts/78007), [DISA STIG macOS 26](https://cyber.trackr.live/stig/Apple_macOS_26_%28Tahoe%29/1/4))，但仅打开面板，无法预选目标 MAC | 不碰私有 `BluetoothManager.framework`；兜底统一跳转系统设置，配合 `IOBluetoothDevice.register(forConnectNotifications:selector:)` + `pairedDevices()` 监听配对完成自动衔接弹窗 |

---

## 4. 三类设备配对协议与方案横向对比

### 4.1 协议与能力对比矩阵

| 维度 | A. 苹果耳机（AirPods / Beats W1/H1/H2） | B. 小米 / Redmi 耳机 | C. 其他蓝牙耳机（Sony / Bose / Samsung / 通用） |
| :--- | :--- | :--- | :--- |
| **BLE 配对模式信号** | Company ID `0x004C`，Type `0x07`：**`payload[2] == 0x00`**（配对模式，白灯闪烁）vs `0x01`（已配对常规开盖）[airpods-notify](https://github.com/fischejo/airpods-notify/blob/master/doc/proximity_protocol.md) | 1. 国内/通用主力：Service Data `0xFD2D` 中 **`b[5]` 配对状态位**（项目 `xiaomi_mma.rs` 已定位该字节，具体位值待 Phase 0 标定）；<br>2. 国际版部分机型：同步发 Google Fast Pair `0xFE2C` | 1. **Google Fast Pair (`0xFE2C`)**：裸 **3 字节 Model ID** 且命中**耳机 Model ID 白名单**；<br>2. **Microsoft Swift Pair (`0x0006`)**：Beacon ID **`0x03`**，仅放行 `Sub-Scenario ∈ {0x01, 0x02}`（**排除 `0x00` LE-only**）；<br>3. 无信标纯通用设备：**不自动弹窗** |
| **BLE 是否暴露经典 MAC** | 已配对态（`0x01`）：**否**（RPA 轮转 + 16B 加密尾）；<br>配对态（`0x00`）：早期社区资料称偏移 `5..10` 含 6B MAC，但与公开加密载荷资料存在差异，**H1/H2 必须经 Phase 0 实机抓包确认** | **是**：项目实测 `0xFF00` 载荷含 6B 倒序经典 MAC（`xiaomi_mma.rs` 已实现）；社区亦验证部分机型 `0x038F` 偏移 `13..18` / `20..25` 含经典 MAC ([MiPods REA](https://github.com/JackWPP/MiPods/blob/main/research/rea/findings.md)) | **Fast Pair (`0xFE2C`)**：**否**；<br>**Swift Pair (`0x0006`)**：`0x01`（BR/EDR-only）主包**必含小端经典 MAC**（注意 CoreBluetooth 无 AD 头，须严格校准切片与字节反转）；`0x02`（双模 SC）**不含** ([Microsoft Learn](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/bluetooth-swift-pair)) |
| **BLE → Classic 桥接方式** | 默认不走直配而引导系统设置；若 Phase 0 证实直配无副作用且 `0x00` 含有效 MAC 则可直用，否则走受控 Inquiry 候选确认 | **直接从 BLE 提取经典 MAC**（零 Inquiry 延迟）；若 `IOBluetoothDevicePair` 报缓存未命中（且非 Stale Link Key），再按需 5s Inquiry 刷新该 MAC | Swift Pair `0x01` 直取小端 MAC；Fast Pair / Swift Pair `0x02` 走按需 Inquiry（复用 `isHeadphoneDevice` 过滤耳机小类），须名称/OUI 正向关联或用户点选候选，**严禁仅凭命中 1 台静默直配** |
| **`IOBluetoothDevicePair` 可行性** | **技术可行但生态有损**（仅标准 BR/EDR，不触发 MagicPairing / iCloud 同步） | **高可行性**（标准双模 BR/EDR + BLE，SSP Just Works） | **可行**（`0x01`/`0x02` 与 Fast Pair 均保留标准 BR/EDR 配对能力；`0x00` LE-only 不可用） |
| **原生体验与功能权衡** | 苹果用户对 iCloud Keychain 同步、查找、自动切换预期极强；默认单主按钮引导系统设置体验最稳妥，且配对后 LidPop 仍可通过 CoreAudio `'lstm'` + `IOPS` 自动接管 | **体验最完整**：macOS 无小米官方客户端，通过 LidPop 一键配对后自动切输出并建链 RFCOMM/RCSP（含 SAFER+ 鉴权），立即可用三段电量、降噪档位与佩戴检测 | Fast Pair 缺少厂商防伪私钥无法走 GATT 握手，仅作触发器与型号识别；配对后提供标准音频切换与系统电量，厂商私有控制后续按机型补驱动 |

### 4.2 逐类方案拆解

#### A. 苹果耳机（AirPods / Beats）
- **现有代码基础**：`crates/lidpop-core/src/apple.rs` 已解析 `AppleProximityPreview.pairing_mode`（`payload[2]`：`0x01` 已配对，`0x00` 配对模式），`driver/apple.rs` 只需将其透传至 `AdvertisementInfo`。
- **推荐交互（单主按钮，零心智负担）**：
  - 检测到 `pairing_mode == 0x00` 且满足极近场与防刷屏门禁时，弹窗展示高清硬件图与型号名称；
  - **默认单一主按钮**：「在系统设置中配对」（一键直达 `x-apple.systempreferences:com.apple.BluetoothSettings`），并预置目标抑制令牌；用户在系统设置点击连接后，由 LidPop 的 `BluetoothConnectionWatcher` + `syncAppleBindingsFromIops` 自动接管弹窗无缝转正为已连接电量/降噪卡片；
  - 仅在 Phase 0 证实 `IOBluetoothDevicePair` 配对 AirPods 不影响 iCloud 同步、`'lstm'` 与 `IOPS` 时，才考虑在高级设置中开放应用内直配。

#### B. 小米 / Redmi 耳机（最高优先级完整闭环）
- **现有代码基础**：`driver/xiaomi_mma.rs` 已具备 `0xFD2D` 解析（含 `b[5]` 字节位置注释）、`0xFF00` 倒序经典 MAC 提取与 `0x038F` 主电量源解析；`ClassicBluetoothBridge.swift` 已具备 RFCOMM 三级 SDP 回退链与 `CoreAudioBridge` 只切输出保护。
- **推荐流程**：
  1. 检测到 `0xFD2D` `b[5]` 处于配对态 + 未配对 + 极近场多包中位数确认；
  2. 从同设备聚合的 `0xFF00`（或 `0x038F`）拿到 `classic_mac`；
  3. 弹窗展示型号主视觉与主按钮「配对并连接」；
  4. 用户点击后，在专属 RunLoop 线程调用 `IOBluetoothDevicePair`（超时/取消可随时中断）；若因未进基带缓存报 `NotFound`/`Timeout` 且非 Stale Link Key，自动做 1 次短时定向 Inquiry 后重试；
  5. 配对成功 → 进入事件驱动后置管线：检查 `isConnected()` 决定是否 `openConnection()` → 等待 `CoreAudio` 端点注册后切默认输出（确认输入未被系统切走）→ 退避重试建链 RCSP 同步电量/降噪 → 弹窗原子转正为已连接态。

#### C. 其他蓝牙耳机（Google Fast Pair / Microsoft Swift Pair）
- **Google Fast Pair（`0xFE2C`）**：仅放行载荷长度严格为 3 字节且命中内置**耳机 Model ID 白名单**（如 Sony WF/WH、Bose QC、Pixel Buds、JBL、Anker Soundcore 等高频机型）的设备，避免智能手表/追踪器/键鼠误触发。
- **Microsoft Swift Pair（`0x0006`）**：校验 `payload[0] == 0x03` 且按子场景校验最小长度；**忽略 `Sub-Scenario == 0x00`（LE-only）**；`0x01` 解析小端 MAC 直配；`0x02` 走受控 Inquiry。
- **受控 Inquiry 消歧策略（无 MAC 路径）**：点击「配对并连接」后触发按需 Inquiry（复用 `ClassicBluetoothBridge.isHeadphoneDevice(_:)` 过滤耳机 Minor 类且 `!device.isPaired()`）；仅当候选设备名称/OUI 与 BLE 广播型号正向匹配且唯一时直接配对，否则在弹窗内列出候选设备名供用户点击确认，或直接提供「在系统设置中配对」。

---

## 5. 结合 LidPop 现有架构的落地方案

沿用 LidPop「纯 Rust 核心引擎（`lidpop-core`）+ UniFFI（`lidpop-ffi`）+ macOS 原生壳（`HalBridge` + `LidPopApp`）」分层，并补齐复审发现的全部安全、并发与状态机契约：

### 5.1 广播模型与驱动层（`crates/lidpop-core`）

1. **`model.rs` / `driver/mod.rs`**：
   - 新增 `PairingSignal` 枚举：`None` / `VendorExplicit` / `FastPairDiscoverable` / `SwiftPairBrEdr` / `SwiftPairDualMode`；
   - `AdvertisementInfo` 与 `HeadphoneState` 新增 `pub pairing_signal: PairingSignal`。
2. **`driver/apple.rs`**：透传 `p.pairing_mode == 0x00` 为 `PairingSignal::VendorExplicit`。
3. **`driver/xiaomi_mma.rs`**：按 Phase 0 实机标定的 `b[5]` 位掩码输出 `PairingSignal::VendorExplicit`。
4. **新增 `driver/pairing_beacon.rs`（Phase 3）**：解析 `0xFE2C`（3B 白名单耳机 Model ID）与 `0x0006`（`0x03` + `0x01/0x02` 严格边界校验与小端 MAC 解析，排除 `0x00`），注册在品牌驱动之后。

### 5.2 极近场门禁、防洪泛熔断与原子交接（`crates/lidpop-core/src/engine.rs`）

在 `ProximityEngine` 中新增独立的未配对配对态通道，严格执行**五重门禁（全满足才放行）**：

1. **门禁 1（功能开关与场景静默）**：
   - V1 默认关闭（Opt-in：`config.pairing_popup.enabled = false`）；
   - 复用 `PresentationGuard`（投屏/全屏静默），**并扩展通话与听音静默**：当麦克风处于活跃通话态（Zoom/Teams/FaceTime/会议）或已有已配对耳机正在播放音频时，静默未配对弹窗且禁止自动抢占音频输出。
2. **门禁 2（全局防 BLE 广播洪泛熔断器）**：
   - 跨所有未配对设备维护全局滑动窗限流：**全局每 60 秒最多触发 1 次未配对弹窗**；
   - 若 60 秒内检测到 **≥3 个不同陌生配对态广播源**，自动触发 **15 分钟「拥挤/防刷屏静默熔断」**（可在菜单栏状态提示并允许手动解除），彻底阻断 Flipper Zero / AppleJuice / Swift Pair 刷屏攻击。
3. **门禁 3（明确配对信号 + 未配对校验）**：
   - `info.pairing_signal != PairingSignal::None`；
   - 不在 `paired_macs`、不在 `bound_device_ids`、不在用户忽略名单；
   - 多设备仲裁：同时存在多台满足条件的未配对耳机时，按「已知 `classic_mac` 优先 → RSSI 中位数更强优先」选出唯一胜者并锁定，避免弹窗在两台设备间来回跳变。
4. **门禁 4（极近场中位数多包确认）**：
   - 沿用现有 `engine.rs` 的 RSSI 合法区间过滤（`-120..=0`，已排除 `127` 哨兵值）与 `ble.rs` 连续广播流；
   - 滑动窗 `2000 ms` 内至少 **3 个去重样本**，且 **RSSI 中位数** ≥ 阈值（替代易受多径尖峰污染的 2 包均值）；
   - 灵敏度档位可配：默认 **标准 `-48 dBm`**，提供 **贴近 `-42 dBm`**（开放办公区）与 **宽松 `-55 dBm`**（兼容 MacBook 合盖 / 桌下 Mac mini / Mac Studio）；若广播带 `TxPower` 则支持路径损耗补偿。
5. **门禁 5（隐私安全的分级退避 + 原子状态交接）**：
   - **退避键隔离（防 RPA 失效与跨硬件误伤）**：
     - 小米等含 `classic_mac` 设备：以**仅存内存的会话加盐 `classic_mac` 哈希**为键，点击「暂不提醒」静默 5 分钟，24 小时内二次关闭静默 24 小时；点击「忽略此设备」加入可管理的忽略名单；
     - 苹果/Fast Pair 等匿名 RPA 设备：同 `model_id` 手动关闭仅静默 **5–10 分钟**（不做 24 小时跨硬件封禁，避免误伤用户新买的同款耳机）；
   - **隐私红线**：未配对退避记录**严禁明文落盘陌生人 MAC**；日志层严禁打印陌生人明文 MAC、原始 BLE 载荷及 `numericValue`；
   - **与已配对状态机的原子交接**：用户点击「配对并连接」或「在系统设置中配对」时，向 `ProximityEngine` 写入带 TTL（60s）的 `PendingPairingSuppression` 令牌；设备连上系统后，原子将对应 `classic_mac` 在已配对轨道置为 `Latched` 并原地复用当前弹窗切换至已连接卡片，彻底杜绝双重弹窗。

### 5.3 HAL 与 macOS 配对桥接层（`hal.rs` + `lidpop-ffi` + `HalBridge`）

1. **`PlatformHal` 扩展（`crates/lidpop-core/src/hal.rs`）**：
   - `fn pair_classic_device(&self, address: String, timeout_secs: u8) -> Result<(), HalError>;`
   - `fn cancel_pairing(&self);`
   - `fn discover_classic_audio_candidates(&self, timeout_secs: u8) -> Result<Vec<DiscoveredClassicDevice>, HalError>;`
   - `HalError` 新增 `PairingTimeout(String)`、`PairingCancelled`、`PairingNumericConfirmRequired { address: String, numeric_value: u32 }`、`PairingStaleLinkKey(String)`、`PairingFailed { address: String, code: i32 }`。
2. **macOS Swift 实现（新增 `platforms/macos/Sources/HalBridge/BluetoothPairingBridge.swift`）**：
   - **独立 RunLoop 线程**：启动一条常驻后台 `Thread`（`CFRunLoopRun()`），所有 `IOBluetoothDevicePair` 与 `IOBluetoothDeviceInquiry` 的创建、`start()`、`stop()` 及 delegate 回调均在该线程串行执行，完全隔离主 RunLoop 菜单栏追踪饥饿问题；
   - **一次性原子结算与生命周期安全**：使用 `OSAllocatedUnfairLock` 维护 `activeSession` 状态机（`idle / inquiring / pairing / cancelling / completed`），保证取消、超时、回调三路竞态下只结算一次；`stop()` 后保持对象与 delegate 强引用直到收到终态回调或经过 2 秒清理宽限期，彻底消除 UAF；
   - **SSP 安全策略**：`devicePairingUserConfirmationRequest(_:numericValue:)` 绝不自动 `replyUserConfirmation(true)`，改为挂起并回调 UI 进入 `NumericConfirm` 态等待用户显式点击确认/拒绝（或超时自动 `false`）；`devicePairingPINCodeRequest(_:)` 直接调用 `stop()` 并返回兜底错误引导系统设置；
   - **Stale Link Key 识别**：发起配对前检查 `device.isPaired()`，若系统已配对但连接失败（或报 `0x1f`），返回 `PairingStaleLinkKey` 引导用户在系统蓝牙中先忽略旧记录；
   - **事件驱动后置衔接**：配对成功后检查 `device.isConnected()`（已连则跳过 `openConnection()` 防 `0x0b`/`0x0c` 撞车）；通过监听 `kAudioHardwarePropertyDevices` + 5s 内短轮询等待音频端点注册后再切默认输出（严禁切默认输入，并复核默认输入未被系统切走）；对 `syncAppleBindingsFromIops` 与小米 RCSP 建链采用有界退避重试。

### 5.4 弹窗 UI 与交互状态流（`LidPopApp`）

统一按钮文案（主按钮统一称「配对并连接」，Apple 默认主按钮「在系统设置中配对」），明确区分「暂不提醒（关闭/冷却）」与「忽略此设备」，并覆盖分段进度、取消操作、休眠/关蓝牙清理与重试上限（最多重试 1 次）：

```text
[满足五重门禁：未配对 + 极近场中位数 + 配对态 + 未熔断]
        │
        ▼
┌─────────────────────────────────────────────┐
│  PairingPrompt（未配对引导态，12s 自动收起）  │
│  · 型号主视觉 + 「发现待配对耳机」            │
│  · 小米/SwiftPair 0x01：「配对并连接」        │
│  · Apple 默认：「在系统设置中配对」           │
│  · 右上角关闭（暂不提醒） / 「忽略此设备」     │
└──────────────┬──────────────────────────────┘
               │ 点击「配对并连接」
               ▼
┌─────────────────────────────────────────────┐
│  PairingInProgress（冻结倒计时，总预算 20s）  │
│  · 分段进度：「搜索附近设备…」→「正在配对…」  │
│    →「正在连接音频…」                        │
│  · 显式「取消」按钮 / Esc 随时安全中止        │
│  · 若需选候选 / SSP 6位码：切入确认子态       │
└───────┬─────────────────────────┬───────────┘
   成功 │                         │ 失败 / 超时 / Stale Link Key
        ▼                         ▼
┌───────────────────────┐  ┌─────────────────────────────────┐
│  Connected（原地转正） │  │  PairingFailed（最多重试 1 次）  │
│  · 原子置已配对 Latched│  │  · 简明原因（含 Stale Link Key 提示）│
│  · 切音频输出不动输入   │  │  · 「重试」(≤1次) /「打开系统设置」│
│  · 小米建链 RCSP 同步  │  │  · 监听系统连接完成自动原地转正   │
│  · Apple 触发 IOPS 绑定│  └─────────────────────────────────┘
└───────────────────────┘
```

---

## 6. 分阶段实施与扩展版 Phase 0 真机验证清单

### Phase 0：低成本真机验证（1–2 天，无侵入）

借助现有 `scripts/capture-device.sh` 与 `scripts/probe-macos-bt.swift`（新增只读/冒烟测试分支），在动正式代码前闭环全部 9 项关键假设：
1. **AirPods / Beats 配对态抓包**：长按背面按钮至白灯闪烁，录制 `0x07` 广播，验证 `payload[2] == 0x00` 以及 H1/H2 机型偏移 `5..10` 是否包含明文经典 MAC。
2. **小米耳机配对态抓包**：将 Redmi Buds 5 Pro 等机型长按进配对模式，标定 `0xFD2D` `b[5]` 位掩码及未配对态 `0xFF00` 经典 MAC 是否稳定广播。
3. **负样本矩阵验证**：分别抓取**已配对**小米与 AirPods 在开盖、充电、戴耳、手机断连状态下的 `0xFD2D b[5]` 与 `0x07` 广播，确认零误判为配对模式。
4. **全量 `IOBluetoothDevicePairDelegate` 回调实测**：覆盖 Redmi Buds 5 Pro、AirPods 与第三方耳机（如 Sony/Bose/JBL），逐个记录是否触发 `devicePairingUserConfirmationRequest`（确认 SSP Just Works 是否静默）、直连已知 MAC vs 先做 `inquiryLength = 4` 再连的成功率差异。
5. **配对后时序基线（P95）**：打点记录 `devicePairingFinished → isConnected() → CoreAudio AudioDeviceID 注册 → IOPS 电量就绪 → RFCOMM RCSP 握手完成` 各阶段耗时，并确认系统未隐式切走默认输入设备。
6. **拥挤射频与共存测试**：同时开启 2+ 台未配对音频设备（含蓝牙音箱）验证 `isHeadphoneDevice` 过滤与候选消歧；在已连耳机播放 A2DP 音乐 + 2.4 GHz Wi-Fi 负载下触发按需 Inquiry，实测音频卡顿与 Wi-Fi 抖动。
7. **Stale Link Key 实测**：配对耳机后将其恢复出厂设置（macOS 仍留 `isPaired() == true`），验证报错码与恢复引导。
8. **RSSI 物理距离标定**：在 10 cm / 30 cm / 50 cm / 1 m（开盖/半开盖）以及 MacBook 开盖/合盖下采样 RSSI，校准三档灵敏度默认值。
9. **RunLoop 启停压测与异常态**：在 0.5s / 2s / 15s 反复取消重启 `IOBluetoothDevicePair` 与 `Inquiry`，并测试中途关蓝牙、休眠唤醒及撤回 TCC 蓝牙权限，确认零死锁、零崩溃。

### Phase 1：核心框架 + 小米一键直配闭环
- `lidpop-core` 落地 `PairingSignal`、五重门禁（含全局防洪泛熔断与原子交接令牌）、隐私安全内存退避与离线回放单测；
- `HalBridge` 落地独立 RunLoop 线程版 `BluetoothPairingBridge`、事件驱动后置连接管线与系统设置兜底；
- `LidPopApp` 落地 Opt-in 实验开关、灵敏度档位、通话/听音静默、分段进度/取消/NumericConfirm 交互卡片。

### Phase 2：苹果耳机差异化引导
- `driver/apple.rs` 透传 `pairing_mode == 0x00`；
- 落地单主按钮「在系统设置中配对」+ 抑制令牌 + `BluetoothConnectionWatcher` / `syncAppleBindingsFromIops` 自动转正闭环。

### Phase 3：Google Fast Pair / Microsoft Swift Pair 扩展
- 落地 `driver/pairing_beacon.rs`（`0xFE2C` 耳机 Model ID 白名单、`0x0006` `0x01/0x02` 严格解析与 `0x00` 排除）及受控 Inquiry 候选确认流。

---

## 7. 双路独立复审修订记录（v1 → v2）

| 复审项 | 评估结论 | v2 修订落地 |
| :--- | :--- | :--- |
| 盲调 `replyUserConfirmation(true)` 破坏 SSP MITM 防护 | **采纳（P0）** | 严禁自动确认，新增 `NumericConfirm` 用户确认子态并显式中止 `PINCodeRequest` |
| Inquiry 凭 `match_count == 1` 自动配对风险 & `0xFE2C` 非耳机污染 | **采纳（P0）** | 禁止凭数量唯一盲配，需名称/OUI 正向关联或候选点选；`0xFE2C` 增加耳机 Model ID 白名单；复用已有 `ClassicBluetoothBridge.isHeadphoneDevice`（已含 Minor 类过滤） |
| `BluetoothPairingBridge` RunLoop 饥饿、死锁与 UAF | **采纳（P0）** | 改为独立常驻 `Thread` + 专属 `CFRunLoop` + `OSAllocatedUnfairLock` 一次性结算 + 延迟清理强引用 |
| Swift Pair `Sub-Scenario == 0x00`（LE-only）与小端 MAC 切片 | **采纳（P0）** | 明确排除 `0x00`，补充 `0x01` 无 AD 头小端 MAC 解析校验 |
| 配对成功后线性链路竞态（`openConnection`/CoreAudio/IOPS/RFCOMM） | **采纳（P0）** | 改为事件驱动 + 有界重试状态机，并核查 HFP 未切走默认输入 |
| 缺少全局 BLE 广播洪泛熔断器（Flipper Zero / AppleJuice） | **采纳（P0）** | 新增全局 60s 频控 + 60s 内 ≥3 陌生源触发 15 分钟熔断 |
| 未配对通道与已配对状态机双重弹窗竞态 | **采纳（P0）** | 新增 `PendingPairingSuppression` 原子交接令牌，配对成功后原地转正 `Latched` |
| 陌生人设备隐私与日志泄露 | **采纳（P0）** | 退避表仅存内存（小米存加盐哈希），严禁日志打印陌生人明文 MAC、原始载荷及 `numericValue` |
| 固定 `-45 dBm` 2 包均值过脆 / RPA 冷却矛盾 / 通话静默 / Apple 简化 / Opt-in | **采纳（P1）** | 改为 3 包中位数 + 三档灵敏度；匿名 RPA 不做 24h 同型号封禁；扩展通话/听音静默；Apple 默认单主按钮走系统设置；V1 默认关闭（Opt-in） |
| `isHeadphoneDevice` 过滤 Minor 类、`RSSI == 127` 与重复广播扫描 | **核查后确认已有** | 代码核查证实 `ClassicBluetoothBridge.isHeadphoneDevice`、`engine.rs`（`-120..=0`）与 `ble.rs` 均已覆盖，文档中直接标明复用 |

---

## 8. 参考来源

- Apple Developer Documentation — [IOBluetoothDevicePair](https://developer.apple.com/documentation/iobluetooth/iobluetoothdevicepair) / [IOBluetoothDeviceInquiry](https://developer.apple.com/documentation/iobluetooth/iobluetoothdeviceinquiry) / [IOBluetoothDevice](https://developer.apple.com/documentation/iobluetooth/iobluetoothdevice) / [com.apple.security.device.bluetooth](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.device.bluetooth)
- Apple Support & Compliance — [Connect AirPods to Mac (Sep 2026)](https://support.apple.com/en-us/118576) / [Apple Platform Security: Bluetooth](https://support.apple.com/en-mn/guide/security-pdf/sec82597d97e/web) / [Apple DMA Compliance Report (Mar 2026)](https://www.apple.com/legal/dma/NCS-March-2026.pdf)
- Google Fast Pair — [Provider Specification](https://developers.google.com/nearby/fast-pair/specifications/service/provider) / [Characteristics](https://developers.google.com/nearby/fast-pair/specifications/characteristics) / [Certification Guidelines](https://developers.google.com/nearby/fast-pair/fast-pair-certification-guideline) / [Configuration & TxPower](https://developers.google.com/nearby/fast-pair/specifications/configuration) / [FAQ](https://developers.google.com/nearby/fast-pair/fast-pair-faq)
- Microsoft Learn — [Bluetooth Swift Pair](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/bluetooth-swift-pair)
- 开源社区与协议分析 — [furiousMAC/continuity](https://github.com/furiousMAC/continuity/blob/master/messages/proximity_pairing.md) / [fischejo/airpods-notify](https://github.com/fischejo/airpods-notify/blob/master/doc/proximity_protocol.md) / [JackWPP/MiPods REA findings](https://github.com/JackWPP/MiPods/blob/main/research/rea/findings.md) / [toy/blueutil](https://github.com/toy/blueutil) / [BeatsBar](https://github.com/mahdi-salmanzade/BeatsBar) / [AirBuddy 3](https://airbuddy.app/) / [ToothFairy](https://c-command.com/toothfairy/)
