# 耳机电池采集与存储引擎长期优化方案

> 文档状态：**已修订（双独立评审收敛）**  
> 创建日期：2027-01-02  
> 修订依据：结合仓库真实源码完成 macOS 系统/音频与 Rust 存储/分析双独立架构评审后修订  
> 关联文档：[battery-analytics-redesign.md](./battery-analytics-redesign.md)、[architecture.md](./architecture.md)  
> 适用范围：`platforms/macos/Sources/HalBridge/`、`platforms/macos/Sources/LidPopApp/Battery/`、`platforms/macos/Sources/LidPopApp/AppState.swift`、`crates/lidpop-core/src/battery/`、`crates/lidpop-ffi/`

---

## 1. 背景与目标边界

### 1.1 当前已落地的短期止血
在 `3b6d7c6` 及随后的稳定性收敛中，采集与分析链路已完成第一阶段止血：
- **写盘串行化**：`BatteryCollectionCoordinator` 成为唯一串行写盘管线（`lidpop.battery-collector`），普通采样（含 CoreAudio 查询）、断连边界、系统休眠/唤醒均按 FIFO 入库。
- **采集节流与事件化基础**：`AccessoryPowerMonitor` 已通过 Darwin 通知（`com.apple.system.accpowersources.{source,attach,timeremaining}`）监听 Apple 外设电源；`AppleNativeControlBridge` 已监听 CoreAudio 设备热插拔与 `'lstm'`；`CoreAudioBridge.audioActivity(mac:)` 单次遍历设备；`AppState` 对无状态变化的 BLE 广播按 5s 节流。
- **分析与读盘异步化**：`get_report_with_live` + `loadBatteryDashboardAsync` + `loadLiveBatteryEstimateAsync` 消除了主线程同步读盘；`get_session_timeline` 按会话涉及月份切片读盘。

### 1.2 面向 6–12 个月的真实瓶颈与现存隐患（评审校核后）
结合真实源码排查，当前架构需要按优先级解决四类问题：
1. **Swift 侧充电态真源分裂与源头语义缺失（现存缺陷）**：`AppState.displayBattery` 与 `resolveBatteryContext` 对 Apple 充电位的合并逻辑不一致（前者缺少入耳互斥且直接用 BLE 覆盖原生位）；`AppleNativeControlBridge.readBatteryState` 未透传 `chargingAuthoritative`；`captureBatterySamples` 在入队前提前抓取 `nowMs`，与异步 `audioActivity` 存在时间戳错位。
2. **存储与查询热路径存在大量“零风险可直砍”的冗余开销（现存热点）**：`AppState.loadBatteryDashboardAsync` 离线场景会连续读全盘并跑 `build_report` 两次；`BatteryStore::record_sample` 每条写入都读盘反序列化 `meta.json`；`list_devices` 跑完完整 180 天 `build_report` 后丢弃 ~90% 字段；`build_report` 内部对全量样本重复 `collect + sort` 4 次；`save_meta`/`save_summary` 为非原子写；`report.timeline` 全仓库仅 3 处取 `.last` 却每次跨 FFI 传 480 点。
3. **轮询未真正收敛 + 音频活跃态仍靠轮询**：`BluetoothConnectionWatcher.sample()` 的 `3.0s` 定时器仍每 3 秒调一次 Apple IOPS（`IOPSCopyPowerSourcesByType(4)`），与已事件化的 `AccessoryPowerMonitor` 重复；同时 `audioActive` / `micActive` 仍依赖 `30s` 轮询，导致短通话/切歌边界偏移。
4. **180 天满载下的锁竞争与解析扩容**：`LidPopRuntime` 对 `battery_store` 的 11 个 FFI 方法全程持有 `Mutex`，读写互斥；满载 180 天且多设备并存时需通过锁外 I/O 与基准测试验证是否需要按月样本缓存。

### 1.3 明确的非目标（Non-Goals）
为避免过度工程化，本方案明确**不做**以下事项：
- **不引入 SQLite**：继续沿用 `meta.json` / `summary.json` / `samples-YYYY-MM.jsonl`，除非完成 Phase C-Lite + 锁外 I/O + 按月样本缓存后，单设备 180 天 P95 仍 `> 50ms` 或新增跨设备任意字段检索需求。
- **现阶段不将多源融合逻辑下沉至 Rust FFI**：在仅有 macOS 单平台消费端时，跨 FFI 拆分细粒度观测输入是负 ROI；先用零依赖纯 Swift 值类型模块落地并覆盖单测，待第 2 个平台真实复用时再下沉。
- **不在 `BatteryStore` 侧做 `< 5s` 音频抖动过滤**：存储层只负责同步追加写与语义去重，音频防抖全部收口在 Swift 采集端。
- **不做独立常驻后台 Daemon / XPC**，**不对 BLE 10% 粗粒度电量插值伪造**，**不做云端同步**。

---

## 2. 长期演进总览（修订后四阶段路线）

| 阶段 | 核心目标 | 涉及层级 | 预期收益 | 优先级 |
| :--- | :--- | :--- | :--- | :--- |
| **Phase B1** | 抽离纯 Swift `BatteryFusionPolicy` + 透传 `chargingAuthoritative` + 对齐采集时间戳 | `HalBridge` / `LidPopApp`（纯 Swift，无 FFI 变更） | 立刻修复展示与采集充电态分裂 Bug；消除源头语义丢失与时间戳错位；可纯单测覆盖 | **P0（立即）** |
| **Phase C-Lite** | 6 项零缓存失效风险的存储/分析直改项（`last_known_point`、去离线双倍读盘、内存 `meta`、原子写、去重复排序、`list_devices` 轻量路径） | `crates/lidpop-core/src/battery/` / `lidpop-ffi` / `AppState` | 直接砍掉离线 50% I/O 与 `build_timeline` 抽稀，消除热路径读 `meta.json` 与归档非原子写风险 | **P0（立即）** |
| **Phase A** | 拆掉 3s Apple IOPS 轮询 + 复用拓扑监听实现 CoreAudio 音频活跃态事件驱动（非对称滞后防抖） | `HalBridge` / `AppState` / `BluetoothConnectionWatcher` | 真正消除 3s IOPS 轮询；通话/切歌边界精度提升至秒级且无提示音噪声；兜底节拍先稳妥调至 `60s` | **P1（近期）** |
| **Phase C-Full** | 两阶段缩锁（锁外 I/O 与分析）+ 基准压测触发的已封口月份 `Vec<BatterySample>` 缓存 | `crates/lidpop-core/src/battery/` / `lidpop-ffi` | 消除读写互斥抖动；仅在实测 180 天 P95 超标时启用零接缝 Bug 的样本级缓存 | **P2（按实测触发）** |
| **Phase B2** | 将 `BatteryFusionPolicy` 下沉为 `crates/lidpop-core/src/battery/fusion.rs` 纯函数契约 | `lidpop-core` / `lidpop-ffi` | 跨平台复用同一套融合规则 | **按需触发（≥2 平台时）** |

---

## 3. P0-1：Phase B1 —— 纯 Swift 多源融合收口与源头修正

### 3.1 现状缺陷（代码级核实）
1. **展示与采集真源分裂**：`AppState.resolveBatteryContext` 已为 Apple 借用 BLE 充电位加上 `wear?.leftInEar != true` 互斥并用 `||` 合并，但菜单栏/弹窗/卡片调用的 `AppState.displayBattery(for:adv:)` 仍直接用 `advBat.chargingLeft` 覆盖 `native.chargingLeft` 且缺少入耳互斥。
2. **`chargingAuthoritative` 丢失且来源标注失真**：`AppleNativeControlBridge.readBatteryState(device:)` 仅在 IOPS 同 PID 唯一命中（`matches.count == 1`）时填充充电位；未命中时静默全填 `false` 且无权威标记。`resolveBatteryContext` 又无条件将来源标为 `.nativeIops`（即使电量实际来自 IOBluetooth 私有 selector）。
3. **时间戳与音频活跃态错位**：`AppState.captureBatterySamples()` 在 `@MainActor` 入队前即抓取 `nowMs`，而 `coreAudio.audioActivity` 在 `lidpop.battery-collector` 异步执行时才查询，队列繁忙或刚唤醒时会拼出「旧时间戳 + 新音频态」。

### 3.2 设计方案
1. **新增零依赖纯 Swift 值类型模块 `BatteryFusionPolicy.swift`（配齐单元测试）**：
   - 同时接管 `AppState.displayBattery`（输出展示投影 `DisplayBatteryProjection`，含 `caseBox` 展示兜底）与 `AppState.resolveBatteryContext`（输出入库主样本，严禁把 10% BLE 数值混入 1% 原生样本），彻底消除双份融合逻辑。
2. **源头补齐权威标记与准确来源**：
   - 在原生电池读取结果中显式区分来源（`.nativeIops` / `.nativeIobt` / `.controlChannel`）并携带 `chargingAuthoritative: Bool`（仅当 IOPS `matches.count == 1` 或控制通道明确上报充电位时为 `true`）。
   - 当 `chargingAuthoritative == true` 时直接信任原生充电位，不再用 BLE 做 `||` 合并或覆盖。
3. **三档辅助位新鲜度模型（替代硬 10s 清空）**：
   - 针对 AirPods 关盖后 BLE Continuity 广播降频/停止的特性，辅助字段（如充电盒电量、未命中 IOPS 时的借用充电位）按 `observedAtMs` 划分三档：
     - `fresh`（`<= 15s`）：允许参与借用充电位与佩戴辅助判断；
     - `retainedStale`（`15s–300s`）：禁止借用瞬态充电位，但展示投影可保留最后一次有效 `caseBox` 电量（避免关盖后 UI 闪空）；
     - `expired`（`> 300s`）：视为未知。
4. **物理互斥不变量受设备能力门控**：
   - 声明 `BatteryCapabilities`（`blePrecision`、`hasControlChargingBits`、`supportsChargingWhileWorn`）。
   - 当 `supportsChargingWhileWorn == false`（入耳式默认）且某侧明确 `inEar == true` 时，强制该侧 `charging = false`；支持边戴边有线充电的头戴式耳机设为 `true`。
   - 某侧电量读数为 `nil` 时，该侧 `charging` 不继承旧快照。
5. **采集时间戳对齐**：
   - `captureBatterySamples()` 将 `nowMs` 的获取下移至 `batteryCoordinator.enqueue(buildSamples:)` 闭包内（或各观测源实际读取时刻），确保与 `coreAudio.audioActivity` 时刻一致。

---

## 4. P0-2：Phase C-Lite —— 零缓存风险的存储与分析直改项

在引入任何进程内缓存之前，先落地以下 6 项**零缓存失效风险、极高 ROI** 的代码直改：

1. **`last_known_point` 替代全量 `report.timeline`（并跳过 `build_timeline`）**：
   - 全仓库 grep 已确认 Swift 端仅 3 处访问 `report.timeline`（`AppState.swift:1611`、`BatteryAnalyticsView.swift:72`、`:724`），全部只取 `.last`。
   - 在 `BatteryReport` 新增 `last_known_point: Option<BatteryTimelinePoint>`（单次线性倒序扫描取末次有效带电量点，O(1) 常数空间），移除或置空 `report.timeline` 并跳过 `build_timeline` 的排序与 480 点抽稀。
2. **修复 `AppState.loadBatteryDashboardAsync` 离线双倍读盘**：
   - 当前设备离线且 `combined.liveEstimate == nil` 时，先调用 `rt.getBatteryReportWithLive(...)` 读一次全盘 + 算一次 `build_report`，紧接着又调 `rt.estimateLiveBattery(...)` **再读一次全盘 + 再算一次 `build_report`**。
   - 改为在 Rust `get_report_with_live` 内当 `live_input == None` 且存在 `last_known_point` 时直接基于刚算好的 `report` 计算离线参考估算（或暴露纯计算 FFI `compute_live_estimate_from_report`），直接砍掉离线场景 50% I/O 与 CPU。
3. **`BatteryStore::record_sample` 内存缓存设备 `meta`**：
   - 当前每条写入样本都会在持锁期间执行 `self.load_meta(&slug)` 读盘反序列化 `meta.json`。
   - 在 `BatteryStore` 内维护 `meta_cache: HashMap<String, BatteryDeviceMeta>`（首次缺失时懒加载，`reset_baseline` / `set_session_excluded` / `clear_device` 同步更新/失效），消除写盘热路径的同步文件读取。
4. **`save_meta` 与 `save_summary` 改为原子写**：
   - 当前直接 `fs::write` 覆写目标文件；在 `prune_old_months_for_device` 写完 `summary.json` 紧接着 `fs::remove_file` 删除旧月度 JSONL 的路径下，一旦进程异常退出会导致归档历史永久损坏。
   - 统一改为写入同目录临时文件（如 `.meta.json.tmp` / `.summary.json.tmp`）并调用 `fs::rename` 原子替换。
5. **消除 `analyzer.rs` 内部 3 次重复 `collect + sort_by_key`**：
   - `load_all_samples` 已按 `ts_ms` 排序，但 `extract_sessions`、`extract_short_fragments`、`build_timeline` 各自内部又重新收集并排序。
   - 内部增加接收已排序切片的 `*_sorted` 入口供 `build_report` 复用（公开函数保持兼容），同时评估在单次遍历中同时产出 `sessions` 与 `short_fragments`。
6. **为 `list_devices` 提供专用轻量摘要路径**：
   - 当前 `list_devices` 对每台设备跑完整 `build_report(..., Days30, ...)` 后丢弃了 `timeline`、`sessions`、`short_fragments`、`trend`、`weekly_trend`。
   - 抽离轻量摘要函数，仅计算 `valid_session_count`、`primary_stat`、`balance_severity`，跳过 `short_fragments`、`trend`、`weekly_trend` 与 `timeline` 计算。

---

## 5. P1：Phase A —— 轮询解耦与 CoreAudio 事件驱动采集

### 5.1 先拆真轮询源：`BluetoothConnectionWatcher` 的 3s Apple IOPS 采样
- 当前 `BluetoothConnectionWatcher.sample()` 每 `3.0s` 遍历已配对设备并对每台已连接 Apple 耳机调用 `AppleNativeControlBridge.readBatteryState`（触发 `IOPSCopyPowerSourcesByType(4)`），与已用 Darwin 通知驱动的 `AccessoryPowerMonitor` 重复。
- **改造**：将 Apple 电量读取从 `3.0s` `NativeSnapshot` 脏检查中剥离，电量变更统一由 `AccessoryPowerMonitor` 通知驱动；`3.0s` 周期仅保留轻量连接态/名称/经典会话健康检查（及无通知机制的佩戴属性低频兜底）。

### 5.2 CoreAudio 音频/麦克风活跃态事件驱动设计
1. **复用设备拓扑监听，禁止双开队列**：
   - `AppleNativeControlBridge` 已监听 `kAudioHardwarePropertyDevices`。抽离共享的 `AudioDeviceTopologyMonitor`（或由单一监听器统一分发设备上下线事件），同时服务 `'lstm'` 与 `isRunningSomewhere` 监听，避免双队列竞态与重复注销。
2. **监听目标与回调安全约束**：
   - 对 UID 包含蓝牙 MAC 的 `AudioDeviceID` 注册 `kAudioDevicePropertyDeviceIsRunningSomewhere`（`kAudioObjectPropertyScopeGlobal`）。
   - 回调块强制 `[weak self]`，回调内**禁止**同步调用 `AudioObjectGetPropertyData` 或抢占 `MainActor` 锁，仅派发异步任务到串行监听队列。
   - `stop()` 显式注销全部监听；`deinit` 避免在可能被回调重入的路径上无条件 `sync` 死锁。
3. **非对称滞后防抖（替代 400ms 固定防抖与 `BatteryStore` 过滤）**：
   - **上沿防抖（`risingDebounce = 2–3s`）**：过滤 macOS 系统提示音、微信/Slack 短音效等瞬态播放，避免无意义唤醒采集队列。
   - **下沿防抖（`fallingDebounce = 10–15s`）**：吸收切歌瞬断、A2DP→HFP 切换以及 `coreaudiod` 停播后的尾部 IOProc 延迟，防止单次听音被切成碎段。
   - 仅当防抖后的 `(outputRunning, inputRunning)` 与上次上报值真正变化时回调 `AppState` 触发采样。
4. **兜底节拍与 Rust 心跳的边界澄清**：
   - **Swift 侧 `BluetoothConnectionWatcher.batteryTickInterval`**：事件监听就绪后先从 `30s` 稳妥放宽至 **`60s`**（待连续 1–2 周真机验证无睡眠/唤醒漏报后再评估是否放宽到 `120–180s`）；若 CoreAudio 监听注册失败，自动保持 `30s`。
   - **Rust 侧 `HEARTBEAT_INTERVAL_MS`**：**维持 `300s`（5 分钟）不变**，不增加空闲态落盘行数。
5. **休眠唤醒重绑与已知硬件盲区**：
   - 收到 `didWakeNotification` 后延迟 **`2–5s`** 再执行 `resyncAudioActivityMonitor()`，避开 `coreaudiod` 与蓝牙协议栈刚唤醒时的瞬态竞态。
   - **已知限制**：AirPods Max（USB-C）插线有线播放且蓝牙同时保持连接时，真实音频跑在隐藏 USB 引擎（`kAudioDevicePropertyIsHidden == 1`），可见蓝牙端点 `isRunningSomewhere` 可能为 `0`，该场景暂列为已知盲区。

---

## 6. P2：Phase C-Full —— 锁外 I/O 与基准触发的样本缓存

### 6.1 两阶段缩锁（替代简单 `Mutex -> RwLock`）
单纯把 `Mutex<BatteryStore>` 换成 `RwLock` 并不能阻止缓存回填时的写锁阻塞。改为**两阶段缩锁**：
- **读路径（`list_devices` / `get_report` / `get_session_timeline` / `export_device`）**：短暂持锁克隆 `base_dir` 及内存态快照 → **完全释放锁后**在调用线程执行磁盘 JSONL 读取与 `build_report` 纯函数计算。
- **写路径（`record_sample` / `record_system_event` / `reset_baseline` / `set_session_excluded` / `clear_device`）**：仅在更新内存状态、原子写 `meta`/`summary`、追加 JSONL 行时短暂持锁。
- 统一处理锁 poison 恢复（替代 `.lock().unwrap()`），防止单次异常导致整个电池模块永久不可用。

### 6.2 基准压测触发的已封口月份样本缓存（放弃“单条接缝”会话缓存）
原草案中“仅存上月最后 1 条样本 + 次月前 12 分钟接缝”的会话缓存会破坏跨月末多小时连续会话、TWS 充放电双状态机、`has_discharge_rebound` 以及 `extract_short_fragments`，且容易因 `meta.json` 变更（`excluded_session_starts`、`form_factor`、`baseline_reset_ms`）产生脏缓存。

因此调整策略为：
1. **压测门槛**：先完成 Phase C-Lite 与两阶段缩锁，用 180 天 × 3–5 台设备的合成/真实数据集实测 `get_report` 与 `list_devices` 的 P95 耗时；**仅当 P95 仍 `> 30ms` 时才启用缓存**。
2. **首选方案（已封口月份 `Vec<BatterySample>` 缓存）**：
   - 仅缓存过去已结束月份（`ym < current_ym`）反序列化后的紧凑 `Vec<BatterySample>`（消除最耗时的 JSONL 解析 I/O），读取时拼接当月最新样本后仍完整跑一次统一状态机。
   - **收益**：彻底杜绝跨月会话切分 Bug、TWS 双状态机 Bug、碎片丢失以及 `form_factor`/`excluded_session_starts` 失效难题。
   - **失效规则**：校验 `(file_len, modified_ms, inode)`，并在 `prune_old_months_for_device` 与 `clear_device` 时显式驱逐对应缓存项。

### 6.3 重评 SQLite 的回退触发条件（Revisit Triggers）
满足以下任一条件时，再重新评估嵌入式 SQLite：
- 开启已封口月份样本缓存后，单设备 180 天 `get_report` P95 仍 `> 50ms`；
- 产品新增跨设备聚合统计或任意时间区间任意字段条件检索需求。

---

## 7. 按需触发：Phase B2 —— 融合引擎下沉 Rust

仅当 LidPop 扩展至第 2 个桌面/移动平台（如 Windows / Linux）且需要共享同一套多源电池融合规则时，再将 Phase B1 验证稳定的纯 Swift `BatteryFusionPolicy` 迁移至 `crates/lidpop-core/src/battery/fusion.rs`。

预设架构边界：
- `fusion.rs` 必须是纯内存、无 I/O、无锁的纯函数模块，与 `BatteryStore` 解耦；
- 采用结构化批量观测快照提交，禁止高频逐字段跨 FFI 调用。

---

## 8. 量化验收指标

| 指标 | 当前基线 | 目标 | 对应阶段 |
| :--- | :--- | :--- | :--- |
| 展示层与入库层充电态一致性 | 存在分裂（`displayBattery` 缺互斥且覆写原生位） | `100%` 单一真源（纯单测覆盖） | Phase B1 |
| 离线打开电池看板全盘读取次数 | `2 次`（`getReportWithLive` + `estimateLive`） | `1 次` | Phase C-Lite |
| `record_sample` 热路径读 `meta.json` 次数 | 每条写入 `1 次` | `0 次`（内存缓存懒加载） | Phase C-Lite |
| `report.timeline` 跨 FFI 传输点数 | 最多 `480 点`（全仓库仅取 `.last`） | `1 点`（`last_known_point`） | Phase C-Lite |
| 长连接静置期 Apple IOPS 轮询频率 | 每 `3s` 一次（`BluetoothConnectionWatcher`） | 事件驱动 + `60s` 兜底 | Phase A |
| 音频/通话工况切分延迟 | `0–30s`（定时轮询） | 上沿 `2–3s` / 下沿 `10–15s`（无短音效抖动） | Phase A |
| 180 天满载单设备 `get_report` P95 | 线性增长（全量解析 + 4 次排序 + 全程互斥锁） | `< 30ms`（C-Lite + 锁外 I/O，不达标再启样本缓存） | Phase C-Lite / C-Full |
| 主线程阻塞时间 | `0ms` | 持续保持 `0ms` | 全部阶段 |
