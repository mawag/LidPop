# LidPop 架构设计

LidPop 采用「跨平台 Rust 核心引擎 + 原生平台壳」的分层架构，核心目标是在保留 macOS 原生毛玻璃交互体验的同时，把蓝牙广播解析、近场防抖和各品牌耳机控制协议沉淀在纯 Rust 层里，方便后续扩展到 Linux / Windows。

## 1. 总体分层

```text
┌────────────────────────────────────────────────────────────────────┐
│           macOS 原生壳（SwiftPM · SwiftUI + AppKit）                │
│  PopupPanel 悬浮窗 │ MenuBarExtra 菜单栏 │ 设置与校准页               │
│  HalBridge: IOBluetooth · CoreAudio · IOPS 外设电源与非耳机过滤     │
└──────────────────────────────▲─────────────────────────────────────┘
                               │ UniFFI proc-macro（静态库 liblidpop_ffi.a）
┌──────────────────────────────┴─────────────────────────────────────┐
│                    lidpop-core（纯 Rust，跨平台）                    │
│  engine：近场防抖与冷却状态机        store：指纹绑定与配置持久化      │
│  battery：采样落盘、会话切分与趋势   ble：btleplug 广播扫描           │
│  hal：平台能力 Trait                 driver（Sans-I/O）：Apple/Xiaomi │
└────────────────────────────────────────────────────────────────────┘
```

职责边界：
- **BLE 广播扫描**由 Rust 层的 `btleplug` 统一完成；
- **经典蓝牙控制通道（L2CAP / RFCOMM）与音频路由**由平台层实现（macOS 上在 `HalBridge` 中通过 `IOBluetooth` 与 `CoreAudio` 桥接），字节流收发交给 Rust 驱动处理；
- **UI 只消费 `DeviceCapabilities` 与 `EngineEvent`**，不按品牌写硬编码分支（例如无降噪设备自动隐藏降噪控件）。

## 2. 仓库目录

```text
LidPop/
├── Cargo.toml                         # Rust Workspace 根配置
├── crates/
│   ├── lidpop-core/                   # 核心引擎（无 FFI 依赖）
│   │   ├── src/
│   │   │   ├── model.rs               # 统一设备模型（HeadphoneState / DeviceCapabilities / EngineEvent）
│   │   │   ├── config.rs              # 近场阈值、冷却与离场配置
│   │   │   ├── engine.rs              # 近场防抖状态机与多广播源聚合
│   │   │   ├── ble.rs                 # btleplug 扫描适配
│   │   │   ├── hal.rs                 # 平台抽象 Trait（ClassicBluetooth / AudioRouter / NativeControl）
│   │   │   ├── store.rs               # 设备指纹绑定与本地持久化
│   │   │   ├── battery/               # 电池采样落盘、会话切分、工况续航与基线趋势（纯 Rust 零 DB 依赖）
│   │   │   │   ├── mod.rs             # 数据模型、默认阈值常量与纯整数 UTC 日期工具
│   │   │   │   ├── analyzer.rs        # 充放电会话切分、双耳均衡度与趋势分析
│   │   │   │   └── store.rs           # 按 MAC 分月 JSONL 存储、180 天归档与 CSV/JSON 导出
│   │   │   ├── apple.rs               # Apple Continuity Proximity Pairing 广播解码
│   │   │   └── driver/
│   │   │       ├── mod.rs             # AdvertisementParser / ControlSession Trait 与注册表
│   │   │       ├── apple.rs           # Apple / Beats 驱动
│   │   │       ├── aap.rs             # Apple Accessory Protocol (L2CAP 0x1001) 编解码
│   │   │       ├── xiaomi_mma.rs      # Xiaomi / Redmi BLE + RCSP 驱动
│   │   │       └── declarative.rs     # 声明式设备描述基础支持
│   │   └── tests/fixtures/            # 脱敏后的回放测试样本
│   ├── lidpop-ffi/                    # UniFFI 绑定层（proc-macro）
│   │   └── src/
│   │       ├── lib.rs                 # FFI 暴露接口与对象入口
│   │       ├── runtime.rs             # 引擎运行循环与经典蓝牙会话调度
│   │       ├── types.rs               # FFI 数据结构与结构化错误映射
│   │       ├── hal_bridge.rs          # Rust 到平台 HAL Trait 的回调桥接
│   │       ├── logging.rs             # Rust log 回调汇入 Swift 文件日志
│   │       └── bin/uniffi-bindgen.rs  # Swift 绑定生成器
│   └── lidpop-cli/                    # 广播扫描、离线回放与诊断 CLI
├── platforms/macos/
│   ├── Package.swift                  # SwiftPM 工程配置
│   ├── Resources/
│   │   ├── Info.plist
│   │   ├── AppIcon.svg / AppIcon.icns
│   │   ├── en.lproj/                  # 英文资源（Localizable.strings / InfoPlist.strings）
│   │   └── zh-Hans.lproj/             # 简体中文资源（Localizable.strings / InfoPlist.strings）
│   └── Sources/
│       ├── HalBridge/                 # IOBluetooth（别名与非耳机过滤）/ CoreAudio / IOPS 外设电源通知 / 文件日志
│       ├── LidPopApp/                 # 菜单栏、无焦点悬浮窗、状态与平台辅助
│       │   ├── AppState.swift         # 全局状态机与 FFI 事件消费
│       │   ├── BluetoothAvailabilityMonitor.swift  # 蓝牙关闭/未授权检测与重启探针
│       │   ├── Localization.swift     # 双语字符串读取与应用内实时切换
│       │   ├── LoginItem.swift        # SMAppService 开机自启封装
│       │   ├── LogBridge.swift        # Rust 核心日志接入文件日志
│       │   ├── MenuBarPopoverView.swift / PopupPanel.swift / PopupCardView.swift
│       │   ├── Settings/              # 按分区拆分的设置页（窗口框架 / 近场校准 / 通用偏好 / 设备管理 / 皮肤外观）
│       │   ├── Battery/               # 独立电池分析窗口（休眠监听协调器 / Swift Charts 图表 / 会话列表）
│       │   └── HeroVisual/            # 矢量造型、阻尼动效引擎与本地皮肤加载回退
│       ├── LidPopFFI/                 # 构建脚本生成的 Swift 绑定（Git 忽略）
│       └── LidPopFFIHeaders/          # C 头文件与 modulemap（构建时生成）
├── scripts/
│   ├── build-macos.sh                 # 一键构建 Rust FFI + UniFFI + SwiftPM + .app / DMG / 采集 CLI
│   ├── capture-device.sh              # 编译并运行单文件脱敏采集工具 lidpop-capture
│   ├── lidpop-capture.swift           # 零依赖单文件脱敏采集向导（支持中英双语）
│   ├── check-i18n.py                  # 校验 en / zh-Hans 与 lidpop-capture 双语 key 完整性
│   ├── generate-app-icon.sh           # 用系统自带工具由 SVG 生成 .icns
│   ├── run-probe-app.sh               # 打包临时 .app 探测系统蓝牙与 SDP 服务
│   └── probe-macos-bt.swift
└── docs/                              # 协议参考、适配指南、皮肤规范、Bose 调研、路线图与排查记录
```

## 3. 几个关键工程设计

### 3.1 近场防抖与防反复弹窗
直接拿固定 RSSI 阈值弹窗，往往会遇到两种体验问题：开盖放到桌面上一直弹，或者拿近耳朵时要等好几包才反应。LidPop 在 `engine.rs` 里把信号拆成两档窗口：
- **极近强信号**直接快弹；
- **常规近场信号**在短时间窗内按去重时间戳计满包数再弹；
- **已绑定开盖直弹**：绑定过且带开盖信号的耳机（如 AirPods）直接凭在盒开盖边沿或事件计数器变化触发，不额外卡近场阈值，收到明确合盖信号时立即收起；
- **防误弹与锁定**：未绑定的 Apple BLE 广播在应用层直接拦截（避免办公室里别人开盖误弹）；弹窗消失后进入冷却期与锁定态（`Latched`），只要设备还留在附近就不会反复打扰，直到广播真正离开一段时间（离场超时）或明确关盖才重置状态。

### 3.2 只切输出，不动输入
在 macOS 上连蓝牙耳机时，如果顺手把系统默认输入也切到耳机，会触发 HFP/SCO 通话模式，音频采样率直接掉到单声道低码率。`CoreAudioBridge` 严格只切换默认输出设备，并在设备刚连上系统、CoreAudio 还没来得及注册端点时做短轮询等待；切回外放时通过 `kAudioDevicePropertyTransportType` 识别内置扬声器，摆脱多语言系统下按设备名匹配的依赖。

### 3.3 Sans-I/O 驱动与回放测试
协议驱动本身不碰 socket 或异步 I/O，只实现「输入字节流 -> 输出指令帧 / 状态补丁」。这样每一家耳机的握手、鉴权、拆包和电量解析都能直接用脱敏样本做离线单元测试，不依赖真机就能跑 CI。

### 3.4 macOS 交互与状态同步
- **低频主舞台与倒计时隔离**：弹窗内 `ActivePopupModel` 只承接设备与弹出状态，把 50ms 倒计时隔离进 `PopupCountdownModel`，避免高频刷新打断动画事务；主视觉由 `HeroVisual/` 下的 `HeadphoneHeroView` 驱动：`TimelineView` 每帧推动 `HeroMotionEngine` 的阻尼弹簧（开盖 / 展开序列、入场焦外拉清与双轴微倾归零、聆听模式切换时触发 3 重瞬态脉冲波与机身弹性共振 `modePulse`），弹窗收起时 `TimelineView` 暂停并复位到起始姿态，后台零空转。
- **主视觉造型与本地皮肤回退链**：每个型号在 `HeroSpecs` 有一份纯代码矢量 `EarbudsCaseSpec` / `OverEarSpec` 作为兜底渲染，同时支持通过 `HeroSkinManager` + `HeroSpriteView` 加载用户本地皮肤目录（`~/Library/Application Support/LidPop/Skins/`）里的贴图，按「本地皮肤 → 内置矢量」回退（详见 [skins.md](skins.md)）。`HeadphoneVisualCatalog` 统一做型号解析，品牌判断只出现在这一处，弹窗卡片仍只读 capabilities。
- **悬停交互与防打扰**：`TrackingVisualEffectView` 在非激活 `NSPanel` 上追踪鼠标移入/移出，悬停时冻结自动收起倒计时；接入 `PresentationGuard` 在镜像投屏或前台全屏演示时自动静默，同时支持陌生设备忽略名单与独立于系统的应用内动效开关（`MotionPreference`）。
- **降噪防闪烁与静默同步**：切换降噪时启用带代际号的 2.5 秒保护窗口（`PendingNoiseSwitch`），屏蔽硬件生效前到达的旧广播回弹；设备刚连上刷新时，Apple/Beats 查 CoreAudio `'lstm'`，小米等经典蓝牙通过 `ensure_control_session_quietly` 静默建链握手拉取初始降噪态。
- **蓝牙可用性引导与授权探针**：`BluetoothAvailabilityMonitor` 监听蓝牙关闭、未授权与硬件不支持 BLE 三类异常态并在菜单栏顶部给出引导卡片；启动时因未授权没扫起来的，蓝牙一恢复可用就自动重试 `start()`。由于进程内 `CBManager.authorization` 不会热刷新，补开权限后通过 `--probe-bluetooth-authorization` 只读子进程探针感知并提示「立即重启」。此外，系统 `bluetoothd` 在休眠唤醒期间重启若撞上 TCC 瞬断，可能把进程内 `IOBluetooth` 的经典蓝牙会话永久留在 `"Unsupported"` 状态（BLE 扫描仍正常但已配对耳机全部消失）；`BluetoothConnectionWatcher` 会复用 3 秒连接采样调用 `ClassicBluetoothBridge.classicSessionState()` 做只读探测，连续 2 次确认卡死且 BLE 可用时触发带 10 分钟跨进程冷却的静默自重启，无法自重启时降级为菜单栏提示卡。无论是应用内重启（透传 `--wait-for-pid`）还是手动重复启动，新实例都会在 `AppState.setupRuntime()` 前异步完成单实例交接并短暂缓冲，避开双实例重叠触发 `bluetoothd` 查询 `RunningBoard` 报 `Code=1` 把 BLE 扫描永久降级为 `DMN:0` 无回调（详见 [classic-bluetooth-session-stuck.md](classic-bluetooth-session-stuck.md)）。
- **统一日志与中英双语**：Rust 引擎与 BLE 扫描日志通过 `lidpop-ffi/src/logging.rs` 汇入 Swift `FileLogger`，由日志抽屉统一按 error / info / debug 分级；界面文案与单文件采集工具共享 `en.lproj` / `zh-Hans.lproj` 双语资源，切语言时依赖 `appLanguage` 触发局部视图刷新，并由 `scripts/check-i18n.py` 在 CI 里拦截漏翻。
- **Apple 原生优先、事件驱动刷新与名称对齐**：`AppleProductSpec` 按蓝牙 `productId` 判定形态和降噪能力，已连接时电量、佩戴和模式以系统原生状态为准，不再按名字盲猜附近 BLE 广播；首次连上时从系统外设电源 `IOPSCopyPowerSourcesByType` 读取精确 CoreBluetooth UUID 完成零猜测自动绑定，并通过 `IOBluetoothDevice` 实时连接通知支持连上即弹窗（与开盖弹窗去重）；`AccessoryPowerMonitor` 监听外设电源 Darwin 通知（`com.apple.system.accpowersources.*`，0.5 秒防抖）配合 3 秒连接采样快照脏检查驱动电量刷新；`ClassicBluetoothBridge.displayName(of:)` 优先读取系统显示别名 `getDisplayName`，确保连接前后名称与系统一致。

### 3.5 电池数据采集与分析（V1）
蓝牙耳机协议拿不到 BMS 的设计容量、电压、温度和循环次数，所以电池模块不去硬编绝对“健康度百分比”，而是老老实实回答续航、双耳偏耗和相对个人基线的变化：
- **零外部依赖存储**：数据落在 `~/Library/Application Support/LidPop/battery/<mac_slug>/` 下（`meta.json` / `summary.json` / `samples-YYYY-MM.jsonl`），按月切分便于到期整月归档清理，不引 `rusqlite` / `chrono` 拖慢通用二进制编译。
- **低耗事件采集与防污染切段**：只采系统已配对设备，以归一化经典蓝牙 MAC 为主键；从 `IOPSCopyPowerSourcesByType` 补全 Apple 充电位（同 `productId` 唯一命中才采信），用 CoreAudio `kAudioDevicePropertyDeviceIsRunningSomewhere` 区分听音、通话麦克风和连接待机。状态变更实时落盘，已连接无变化时 5 分钟补一条心跳；遇到休眠/唤醒、断连、进入充电、电量回升 `> 2%` 或间隔 `> 12 分钟` 立即切段，并跳过 10% 粗粒度广播点。
- **克制统计与本地可控**：仅把持续 `≥ 20 分钟` 且掉电 `≥ 5%` 的 `1%` 精度放电段纳入有效统计（主导工况占比 `≥ 80%`，否则归为混合）；同一主力工况攒够 `≥ 5 次` 且跨度 `≥ 7 天` 建立个人基线，`≥ 21 天` 且近期独立样本 `≥ 3 次` 才进入留存率对比。原始月度 JSONL 保留 180 天，过期先结算并入 `summary.json` 再删旧文件，会话汇总永久保留；独立窗口提供采集开关、异常会话排除、重置基线、CSV / JSON 导出与清空记录。

## 4. 后续演进方向
- **声明式插件体系**：把广播特征、电量偏移、RCSP/RFCOMM 指令模板逐步下沉到 JSON Manifest，让社区给常见新机型做适配时不需要改 Rust 核心代码；
- **更多桌面平台**：`lidpop-core` 已和 macOS 壳解耦，后续可复用核心引擎接入 Linux（GTK4 / Tauri）和 Windows（Tauri）。
