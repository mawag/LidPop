# 耳机离场/关机后状态不更新：排查与修复记录

记录日期：2026-12-10，基线是 `main` 的 `d4983c8`。本文记录问题排查、方案取舍、独立复核后的修正及最终落地的代码改动。

## 现状概览

Beats Studio Pro 关机且系统蓝牙已断开后，菜单栏仍残留"佩戴中 ⌚64%"，且日常点开菜单栏面板时状态刷新滞后。排查发现是三处缺口叠加导致的：**Rust 与 Swift 双缓存只写不删且无离场事件**、**后台连接采样未接入 UI 状态刷新**、以及 **`MenuBarExtra(.window)` 二次点开不触发 `onAppear`**。

落地改动拆成三块：**引擎两级生命周期（15 秒软离场 + 5 分钟硬回收）**、**系统连接变化联动清缓存与单飞刷新**、**菜单栏宿主窗口激活即时重读**。

## 1. 背景

LidPop 是一个 macOS 耳机伴侣应用（蓝牙耳机佩戴、电量、近场卡片与降噪模式检测切换）。核心链路：

- **Rust 核心引擎**（`crates/lidpop-core/src/engine.rs`）：扫描 BLE 广播包，用 `btleplug` 拿到的 `peripheral_id` 或协议指纹拼出 `device_id`，每个 `device_id` 对应一条 `DeviceTrack`（防抖状态机 + 最新设备状态），引擎内部的 `tick()` 周期性推进状态机、判定弹窗超时与离场。
- **FFI 桥接层**（`crates/lidpop-ffi/src/runtime.rs`、`types.rs`）：把引擎的 `EngineEvent` 转成 `FfiEngineEvent` 推给 Swift 侧监听器，并管理经典蓝牙控制会话。
- **macOS Swift UI**（`platforms/macos/Sources/LidPopApp/`）：`AppState.swift` 是全局 `ObservableObject`，通过 `ListenerBridge` 接收 `FfiEngineEvent` 更新 `@Published` 字段（`nearbyDevices`、`pairedDevices`、`nativeStates` 等），`MenuBarPopoverView.swift` / `PopupCardView.swift` 负责渲染。

### 用户报的现象

1. 点开菜单栏弹窗时，界面刷新不及时。
2. Beats Studio Pro 已经关机、系统里也显示未连接，但菜单栏仍挂着"佩戴中 ⌚64%"。

## 2. 排查过程与根因清单

### 2.1 双缓存互相兜底与菜单栏刷新断档

菜单栏渲染卡片时，电量和佩戴状态由两份数据源合并：

```swift
// MenuBarPopoverView.swift
let displayBattery = adv?.battery ?? native?.battery
let displayWear = adv?.wear ?? native?.wear
```

`adv` 来自 `nearbyDevices`（由引擎推送维护），`native` 来自 `nativeStates`（由 `refreshPaired()` 拉取维护）。

`AppleDriver::parse` 本身不解析 `wear`（恒为 `None`），Beats Studio Pro 的佩戴状态走的是双写链路：
1. `refreshPaired()` 调 `rt.refreshNativeState()` -> `AppleNativeControlBridge.readWearState()` 从 `IOBluetoothDevice` 读出佩戴状态；
2. Swift 把结果写进 `nativeStates[norm]`，同时 Rust 侧通过 `apply_patch_for_target` -> `engine.apply_state_patch()` 把 `wear` 回写进 `track.state.wear`，再推 `DeviceUpdated` 更新 `nearbyDevices`。

耳机关机后，`refreshPaired()` 只遍历 `where dev.connected`，对已断开设备既不清 `nativeStates` 也不清 `confirmedNoiseModes`；与此同时引擎里的 `tracks` 从不清理、也不发离场事件。两份缓存互为备份，单清一边另一边还是会把"佩戴中"翻出来。

至于"点开菜单栏或后台挂着时刷新不及时"，追下去有两层原因：
- **后台连接/断开无联动**：`BluetoothConnectionWatcher` 每 3 秒已经在采样系统连接状态，但只写日志不通知 `AppState`，菜单栏收起期间耳机断连或重连，顶栏外露电量徽章和本地缓存都不会变；
- **二次点开菜单栏不走 `onAppear`**：应用使用的是 `MenuBarExtra` + `.menuBarExtraStyle(.window)`，macOS 收起面板时只隐藏底层 `NSWindow`（`orderOut`），并不销毁 SwiftUI 视图树。`MenuBarPopoverView.onAppear` 只在首次点开菜单栏时执行一次，后续再点开图标根本不会触发刷新，连接期间摘戴耳机后的状态自然一直停在老数据上。

### 2.2 引擎与模型层缺口（G1~G8）与处理结论

| # | 位置 | 问题 | 本次处理 |
|---|---|---|---|
| G1 | `engine.rs` `tick()` | 离场超时原本要求 `track.phase != Idle`，从未进入防抖的远场设备永远不会离场，变成附近列表里的"幽灵设备" | **已修**：改为检查 `track.present`，不再限制 `phase != Idle` |
| G2 | `engine.rs` `tick()` | 离场超时只重置 `phase` 和 `window`，不清空 `wear`/`battery`/`rssi`/`connection`，也不推事件 | **已修**：软离场时置 `present = false`、清空瞬态实时字段并推 `DeviceLost` |
| G3 | `engine.rs` + `driver/apple.rs` | 怀疑 Apple 私有地址轮换会导致重复 track；但 `peripheral_id` 在 macOS 下对应 `CBPeripheral.identifier`（CoreBluetooth 本地 UUID），暂无真机证据 | **暂不动**：避免盲目按名字合并误伤同名设备；已有 5 分钟硬回收兜底内存 |
| G4 | `engine.rs` `handle_packet()` | 收到明确关盖信号（`new_lid == Some(false)`）后直接 `return`，不推 `DeviceUpdated` | **已修（前置保护）**：在 `return` 前补推 `DeviceUpdated`；当前内置生产驱动尚未解析 `lid_open`（均为 `None`），仅由单测覆盖 |
| G5 | `engine.rs` `merge_adv()` | `wear` 字段有值才覆盖 | **暂不动**：缺真机样本，避免多帧协议闪烁；软离场清空已解决关机残留 |
| G6 | `engine.rs` `merge_adv()` | `connected_host_tail` 有值才覆盖 | **暂不动**：同 G5，需真机抓包确认各驱动广播对称性后再定 |
| G7 | `engine.rs` `last_peripheral_ts` | 只 `insert` 不删除，长期运行可能缓慢增长 | **已修**：随 5 分钟硬回收同步 `retain` 清理过期条目 |
| G8 | `model.rs` `EngineEvent` | 缺少"设备已离场"事件变体，UI 无法得知设备消失 | **已修**：新增 `EngineEvent::DeviceLost { device_id }` 及 FFI 映射 |

## 3. 方案选型：为什么拆成"软离场 + 延迟硬回收"而不是 15 秒直接删 track

最直观的做法是在 15 秒离场超时后直接把整条 `DeviceTrack` 从 `self.tracks` 删掉，但这会把"UI 实时在场展示"和"跨帧协议指纹记忆"绑死在同一个 15 秒生命周期上。

放到当前生产代码里看，不能 15 秒即删的核心原因是**保留 `classic_mac`**：小米耳机的经典蓝牙 MAC 只在 `0xFF00` 厂商广播包里出现，并非每帧都带。如果十几秒的短暂信号遮挡就把整条 track 抹掉，耳机重现时若先到的是 `0xFD2D` 或 `0x038F` 包，Rust 侧 `apply_state_patch` 的 MAC 匹配和 Swift 侧 `matchedNearby` 的精确匹配都会断档一阵。

同时，引擎状态机也预留了 `last_lid_open` 字段给后续接入真实开合盖广播的驱动使用——保留软离场轨迹并限制只有 `new_lid.is_some()` 才更新记忆，能避免以后开盖设备因短时遮挡或夹杂不含开盖位的广播帧而误触发二次弹窗。

拆成**两级生命周期（15 秒软离场撤 UI + 5 分钟硬回收清内存）**后，UI 及时下线过期状态和底层保留协议记忆各走各的节奏，代码复杂度几乎没增加，边界干净很多。

## 4. 已落地的修复

### 4.1 Rust 引擎与 FFI

- **`crates/lidpop-core/src/model.rs` & `crates/lidpop-ffi/src/types.rs`**：新增 `EngineEvent::DeviceLost { device_id: String }` 和 `FfiEngineEvent::DeviceLost`。
- **`crates/lidpop-core/src/engine.rs`**：
  - `DeviceTrack` 新增 `present: bool`（默认 `true`），新增硬回收阈值常量 `TRACK_HARD_EVICT_MS = 5 * 60 * 1000`（5 分钟）。
  - **软离场**：`tick()` 中只要 `track.present` 且静默达到 `effective_absence_ms()`（复用现有 15 秒协议下限，不改配置），即置 `present = false`、`phase = Idle`、清空 `window` 及瞬态实时字段（`lid_open`、`wear`、`rssi`、`battery`、`noise_control`、`connection = Disconnected`、`missing_bat_ticks`、`last_primary_battery_ms`），**保留 `classic_mac` 与 `last_lid_open`**，并推送 `DeviceLost`（若处于 `PopupActive` 先推 `PopupDismissed { DeviceLeft }`）。
  - **短时重现与非空合并**：`handle_packet()` 收到新包时恢复 `present = true`，不带出离场前残留的 `wear`；`merge_adv()` 与 `last_lid_open` 均仅在 `lid_open.is_some()` 时覆盖，防止多帧广播中夹杂的 `None` 帧冲掉已知开合盖状态。
  - **硬回收**：`!track.present` 且静默超过 `TRACK_HARD_EVICT_MS.max(absence_ms)` 时从 `tracks` 移除，并同步清理 `last_peripheral_ts` 中的过期条目。
  - **隔离过期轨迹**：`devices()` 与 `apply_state_patch()` 只匹配 `present == true` 的 track，堵住迟到的控制通道补丁把已离场设备重新刷活的口子。
  - **合盖补推（G4）**：收到 `new_lid == Some(false)` 时在 `return` 前补推 `DeviceUpdated`。
- **`crates/lidpop-cli/src/main.rs`**：事件打印补上 `EngineEvent::DeviceLost`。

### 4.2 macOS Swift 侧

- **`platforms/macos/Sources/HalBridge/BluetoothConnectionWatcher.swift`**：复用现有 3 秒采样，新增 `onChange` 回调；当系统已配对设备的连接状态或配对列表发生变化时触发通知。
- **`platforms/macos/Sources/LidPopApp/AppState.swift`**：
  - 启动 `connectionWatcher` 时绑定回调，系统连接变化自动在主线程触发 `refreshPaired()`，更新顶栏外露电量徽章与设备列表；
  - `refreshPaired()` 增加单飞合并保护（`isRefreshingPaired` + 挂起合并重跑），避免连接瞬间多路触发并发扫描 CoreAudio / IOBluetooth 或乱序回写主线程；
  - `listPairedDevices()` 抛错时记日志后直接中止本次刷新，不再用空列表覆盖既有 `pairedDevices` 与 `nativeStates`；
  - `refreshPaired()` 正常返回后同步清理已断开/已移除设备在 `nativeStates`、`confirmedNoiseModes`、`lastQuietSyncAt` 中的缓存；
  - `handleEngineEvent` 处理 `.deviceLost(deviceId)`，从 `nearbyDevices` 和 `confirmedNoiseModes` 移除对应项。
- **`platforms/macos/Sources/LidPopApp/MenuBarPopoverView.swift`**：
  - 新增 `MenuBarWindowActivationObserver` 监听菜单栏宿主 `NSWindow.didBecomeKeyNotification`，确保每次点开菜单栏窗口都能立即重读音频路由与已连接耳机的佩戴/电量/降噪状态；
  - `displayWear` 改为 `paired.connected ? (adv?.wear ?? native?.wear) : nil`，未连接时不再渲染佩戴标签，消除耳机刚关机后 BLE 15 秒离场窗口内的残留感。

## 5. 验证记录与后续待办

### 5.1 已完成验证

- **Rust 单元测试（`cargo test`）**：全量通过，含 3 个回归用例：
  - `远场_idle_设备超时也会软离场且不重复推送`（验证 G1 + G2）；
  - `软离场清空佩戴与电量且_5_分钟后硬回收`（验证 `apply_state_patch` 回写的 `wear` 在软离场后被清空、迟到补丁被拦截及 5 分钟硬回收）；
  - `关盖推送状态更新_且开盖设备软离场或夹空帧不误弹窗`（验证 G4、软离场保留 `last_lid_open` 以及中间夹 `None` 帧不冲掉开盖记忆）。
- **macOS 整包构建（`./scripts/build-macos.sh --debug`）**：UniFFI Swift 绑定生成、SwiftPM 编译与 ad-hoc 签名全部通过，产物位于 `target/LidPop.app`。

### 5.2 真机观察项与后续待办

- **真机观察**：
  1. Beats Studio Pro 关机后约 3 秒（一个连接采样周期后）顶栏电量徽章与面板"佩戴中"是否自动清除；
  2. Beats 保持连接状态下摘下/戴上耳机，随后点开菜单栏窗口，佩戴状态是否当场刷新；
  3. Redmi Buds 5 Pro 短暂遮挡重现后的 `classic_mac` 匹配、电量展示与降噪状态同步是否顺畅。
- **后续待办（不在本次改动范围内）**：
  1. **连接期间后台原生状态被动感知**：菜单栏一直不点开、连接也未断开时，摘戴耳机或系统控制中心切换降噪目前不会后台推送到 `AppState`（后续可评估监听 CoreAudio `'lstm'` 属性变化通知）；
  2. **AirPods 开盖能力标记校准**：`AppleDriver` 目前将 AirPods 1/2/3/Pro/Pro2 的 `has_lid_event` 设为 `true`，但 `parse()` 返回 `lid_open: None`，会导致引擎 `lid_trigger_ok` 恒为 `false` 而无法触发近场弹窗，待结合 AirPods 真机广播包校准后再放开；
  3. **多帧广播字段对称性（G3 / G5 / G6）**：待补充更多真机抓包样本后再评估。

## 6. 独立复核闭环记录（2026-12-10）

针对初版改动与文档的独立复核意见，核对全链路源码后已逐项闭环：

1. **修正第 3 节选型主理由与 G4 说明（原 6.2）**：核实全部内置驱动 `lid_open` 当前确为 `None`，已将软离场的核心生产理由修正为保留小米 `classic_mac`，标注 G4 当前仅单测覆盖，修正了第 5 节观察项，并在 `engine.rs` 中将 `last_lid_open` 改为仅 `new_lid.is_some()` 时更新。
2. **补齐菜单栏重复点开不刷新的缺口（原 6.3 延伸）**：复核指出连接保持期间不会自动触发 `refreshPaired()`；进一步核查 `LidPopApp.swift` 发现 `.menuBarExtraStyle(.window)` 收起仅隐藏窗口，导致二次点开菜单栏根本不触发 `onAppear`。已补上宿主 `NSWindow.didBecomeKeyNotification` 监听解决"点开菜单栏不刷新"，并将"不点菜单栏时的连接期后台变化感知"单列进后续待办。
3. **澄清并发握手风险并补上单飞合并（原 6.4）**：复核担心并发调用 `refreshPaired()` 会绕过 Swift 侧 8 秒快照节流导致小米 RFCOMM 静默握手两次；核查 Rust 侧 `runtime.rs` 的 `ensure_control_session_quietly` 确认底层在 `open_channel` 前已通过 `self.sessions` 互斥锁做了原子防重占位，不会发生双连接双握手。不过为避免 Apple 设备并发重复扫描 CoreAudio 端点及异步回写乱序，已在 `AppState.refreshPaired()` 补上单飞合并。
4. **异常保护与文档措辞（原 6.5）**：`listPairedDevices()` 抛错已改为直接中止刷新保留旧缓存；观察项时延表述改为"约 3 秒"，并清理了全文的过程性对话措辞。
