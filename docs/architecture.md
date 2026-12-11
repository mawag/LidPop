# LidPop 架构设计

LidPop 采用「跨平台 Rust 核心引擎 + 原生平台壳」的分层架构，核心目标是在保留 macOS 原生毛玻璃交互体验的同时，把蓝牙广播解析、近场防抖和各品牌耳机控制协议沉淀在纯 Rust 层里，方便后续扩展到 Linux / Windows。

## 1. 总体分层

```text
┌────────────────────────────────────────────────────────────────────┐
│           macOS 原生壳（SwiftPM · SwiftUI + AppKit）                │
│  PopupPanel 悬浮窗 │ MenuBarExtra 菜单栏 │ 设置与校准页               │
│  HalBridge: IOBluetooth(L2CAP/RFCOMM) · CoreAudio · IORegistry      │
└──────────────────────────────▲─────────────────────────────────────┘
                               │ UniFFI proc-macro（静态库 liblidpop_ffi.a）
┌──────────────────────────────┴─────────────────────────────────────┐
│                    lidpop-core（纯 Rust，跨平台）                    │
│  engine：近场防抖与冷却状态机        store：指纹绑定与配置持久化      │
│  ble：btleplug 广播扫描             hal：平台能力 Trait             │
│  driver（Sans-I/O）：Apple · XiaomiMma · Declarative                │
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
│   │   │   ├── apple.rs               # Apple Continuity Proximity Pairing 广播解码
│   │   │   └── driver/
│   │   │       ├── mod.rs             # AdvertisementParser / ControlSession Trait 与注册表
│   │   │       ├── apple.rs           # Apple / Beats 驱动
│   │   │       ├── aap.rs             # Apple Accessory Protocol (L2CAP 0x1001) 编解码
│   │   │       ├── xiaomi_mma.rs      # Xiaomi / Redmi BLE + RCSP 驱动
│   │   │       └── declarative.rs     # 声明式设备描述基础支持
│   │   └── tests/fixtures/            # 脱敏后的回放测试样本
│   ├── lidpop-ffi/                    # UniFFI 绑定层（proc-macro）
│   └── lidpop-cli/                    # 广播扫描、离线回放与诊断 CLI
├── platforms/macos/
│   ├── Package.swift                  # SwiftPM 工程配置
│   ├── Resources/Info.plist
│   └── Sources/
│       ├── HalBridge/                 # IOBluetooth / CoreAudio / IORegistry / 文件日志
│       ├── LidPopApp/                 # 菜单栏(MenuBarPopoverView)、无焦点悬浮窗(PopupPanel/PopupCardView)、3D舞台(HeadphoneStageView)、校准页(SettingsView)、Token(DesignTokens)与状态(AppState)
│       ├── LidPopFFI/                 # 构建脚本生成的 Swift 绑定（Git 忽略）
│       └── LidPopFFIHeaders/          # C 头文件与 modulemap（构建时生成）
├── scripts/
│   ├── build-macos.sh                 # 一键构建 Rust FFI + UniFFI + SwiftPM + .app 打包
│   ├── run-probe-app.sh               # 打包临时 .app 探测系统蓝牙与 SDP 服务
│   └── probe-macos-bt.swift
└── docs/
```

## 3. 几个关键工程设计

### 3.1 近场防抖与防反复弹窗
直接拿固定 RSSI 阈值弹窗，往往会遇到两种体验问题：开盖放到桌面上一直弹，或者拿近耳朵时要等好几包才反应。LidPop 在 `engine.rs` 里把信号拆成两档窗口：
- **极近强信号**直接快弹；
- **常规近场信号**在短时间窗内按去重时间戳计满包数再弹；
- 弹窗消失后进入冷却期与锁定态（`Latched`），只要设备还留在附近就不会反复打扰，直到广播真正离开一段时间（离场超时）才重置状态。

### 3.2 只切输出，不动输入
在 macOS 上连蓝牙耳机时，如果顺手把系统默认输入也切到耳机，会触发 HFP/SCO 通话模式，音频采样率直接掉到单声道低码率。`CoreAudioBridge` 严格只切换默认输出设备，并在设备刚连上系统、CoreAudio 还没来得及注册端点时做短轮询等待，切回外放也只恢复扬声器输出。

### 3.3 Sans-I/O 驱动与回放测试
协议驱动本身不碰 socket 或异步 I/O，只实现「输入字节流 -> 输出指令帧 / 状态补丁」。这样每一家耳机的握手、鉴权、拆包和电量解析都能直接用脱敏样本做离线单元测试，不依赖真机就能跑 CI。

### 3.4 macOS 交互与状态同步
- **低频主舞台与倒计时隔离**：弹窗内 `ActivePopupModel` 只承接设备与弹出状态，把 50ms 倒计时隔离进 `PopupCountdownModel`，避免高频刷新打断动画事务；主视觉由 `HeroVisual/` 下的 `HeadphoneHeroView` 驱动：`TimelineView` 每帧推动 `HeroMotionEngine` 的阻尼弹簧（开盖 / 展开序列、入场焦外拉清与双轴微倾归零、聆听模式切换时触发 3 重瞬态脉冲波与机身弹性共振 `modePulse`），弹窗收起时 `TimelineView` 暂停并复位到起始姿态，后台零空转。
- **主视觉造型与本地皮肤回退链**：每个型号在 `HeroSpecs` 有一份纯代码矢量 `EarbudsCaseSpec` / `OverEarSpec` 作为兜底渲染，同时支持通过 `HeroSkinManager` + `HeroSpriteView` 加载内置默认无商标 3D 渲染图（`Skins/default`）或用户本地皮肤目录（`~/Library/Application Support/LidPop/Skins/`），按「本地皮肤 → 默认 3D 渲染 → 内置矢量」逐级回退（详见 [skins.md](skins.md)）。`HeadphoneVisualCatalog` 统一做型号解析，品牌判断只出现在这一处，弹窗卡片仍只读 capabilities。
- **悬停交互与防打扰**：`TrackingVisualEffectView` 在非激活 `NSPanel` 上追踪鼠标移入/移出，悬停时冻结自动收起倒计时；接入 `PresentationGuard` 在镜像投屏或前台全屏演示时自动静默，同时支持陌生设备忽略名单与独立于系统的应用内动效开关（`MotionPreference`）。
- **降噪防闪烁与静默同步**：切换降噪时启用带代际号的 2.5 秒保护窗口（`PendingNoiseSwitch`），屏蔽硬件生效前到达的旧广播回弹；设备刚连上刷新时，Apple/Beats 查 CoreAudio `'lstm'`，小米等经典蓝牙通过 `ensure_control_session_quietly` 静默建链握手拉取初始降噪态。

## 4. 后续演进方向
- **声明式插件体系**：把广播特征、电量偏移、RCSP/RFCOMM 指令模板逐步下沉到 JSON Manifest，让社区给常见新机型做适配时不需要改 Rust 核心代码；
- **更多桌面平台**：`lidpop-core` 已和 macOS 壳解耦，后续可复用核心引擎接入 Linux（GTK4 / Tauri）和 Windows（Tauri）。
