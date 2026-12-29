# LidPop 项目现状梳理与后续规划设计（v2 · 交叉评审修订版）

> 基线日期：2026-12-23
> 版本基线：`v0.1.0-rc.3`（`main` 分支已合入 PR #16 及 README 徽章）
> 评审状态：已完成三路独立交叉评审（架构与工程健康度 / 产品定位与社区增长 / 落地风险与平台政策审计），并结合仓库一手源码核验完成修订。
> 配套文档：[架构设计](architecture.md) · [路线图明细](roadmap.md) · [未配对近场配对调研 v2](unpaired-proximity-pairing-research.md) · [Bose 协议调研](bose-protocol-research.md)

---

## 1. 核心结论与规划定调

LidPop 核心功能与稳定性已达到公开预览发布门槛，但当前规划若按原草案推进，会同时踩中**版本范围过载**、**无真机提前写协议死代码**、**2026 年 Homebrew 政策变化**和**单体状态膨胀**四个坑。

修订后的总体策略收敛为一句话：**「先轻装摘 `-rc` 发 `v0.1.0` 拿到首批用户与社区样本 → `v0.1.1` 补分发与排障工具 → 克制解耦热点模块并补齐 Swift 测试护栏 → 以独立 Spike 门控验证未配对配对，聚焦发 `v0.2.0`」**。

---

## 2. 项目现状全景（2026-12-23 实测基线）

### 2.1 代码规模与工程健康度
- **核心代码量**：约 **24,731 行**（Rust `lidpop-core` / `lidpop-ffi` / `lidpop-cli` + macOS `LidPopApp` / `HalBridge`，不含自动生成的 FFI 绑定）。
- **质量门禁与 CI**：Rust 工具链锁定 `1.96.0`，95 个 Rust 单元测试全绿；CI 已优化为 Linux（`cargo fmt --check` / `clippy -D warnings` / `cargo test` / `check-i18n.py`）+ 单 macOS job；Release 支持 arm64 + x86_64 通用二进制、DMG/Zip + SHA256 草稿流，以及独立双语脱敏采集工具 `lidpop-capture-macos-universal`。
- **代码热点（需重点防膨胀）**：
  - `platforms/macos/Sources/LidPopApp/AppState.swift`：**108 KB**（所有 `@Published` 状态与业务编排高度集中）。
  - `crates/lidpop-core/src/driver/xiaomi_mma.rs`：**74.6 KB**（BLE 解析、RCSP 协议、双向鉴权、降噪档位混在单文件）。
  - `crates/lidpop-core/src/engine.rs`：**55.7 KB**（近场防抖、绑定、离场、弹窗状态机集中，后续接新通道风险高）。
  - `platforms/macos/Sources/LidPopApp/MenuBarPopoverView.swift`：**46.3 KB**。
- **工程核验事实**：
  - `platforms/macos/Libs/liblidpop_ffi.a`（当前本地构建约 176 MiB）已由 `.gitignore` 正确排除，未进入 Git 历史，无需历史清理，但需关注 Release 静态库体积与 UniFFI 绑定一致性。
  - `platforms/macos/Package.swift` 尚无纯 Swift 逻辑模块与 `testTarget`，`LidPopApp` 直接依赖 `LidPopFFI` 和 `HalBridge`。
  - `crates/lidpop-core/src/battery/store.rs` 已内置 180 天按月自动归档、语义去重与 5 分钟心跳，但尚未引入 `schema_version` 字段。

### 2.2 设备矩阵与已落地能力
- **已真机闭环（3 款）**：
  - **Beats Studio Pro**：CoreAudio `'lstm'` 原生降噪 + 原生电量。
  - **Redmi Buds 5 Pro**：RFCOMM RCSP + 双向鉴权 + 降噪档位控制 + 去设备名精确识别。
  - **AirPods 2**：系统原生优先架构 + 1% IOPS 电量 + 零猜测 UUID 自动绑定 + 系统显示名对齐。
- **定义已就绪、缺真机校验**：AirPods Pro / Pro 2 / AirPods 4 (ANC) 降噪控制；Intel Mac（`x86_64`）产物尚未实机/Rosetta 运行。
- **已完成调研、未动代码**：Bose BMAP 协议（无真机）、未配对设备极近场配对弹窗 v2（已过双路复审，待 Phase 0 真机验证）。
- **已闭环的核心体验**：四段阻尼开盖动效与声学脉冲、本地皮肤热加载回退矢量、中英双语实时切换、开机自启（`SMAppService`）、蓝牙权限/关闭引导与授权重启探针、休眠后经典蓝牙会话卡死探测与静默自愈、单实例交接防 BLE 降级、离场静默 ≥15s 防误弹、连接只切输出不动麦克风、纯本地电池采集与分析 V1（按月 JSONL + `Swift Charts`）。

### 2.3 工作区待清理与文档同步项
- `docs/unpaired-proximity-pairing-research.md`（v2）已标注 `research/draft` 并纳入仓库跟踪。
- `design/` 目录已清理两个旧归档（`LidPop-HD-Sprite-Kit.zip`、`LidPop-HD-Sprite-Kit-v2.zip`），因内含品牌耳机切图，已写入 `.gitignore` 留作本地设计沙盒，不进入公开仓库。
- `docs/roadmap.md` 顶部基线已对齐至 `v0.1.0-rc.3` / `main`（并同步补充 `v0.1.0` 电池最小止血与 `DEVICES.md` 收口项）。

---

## 3. 调整后的分阶段规划设计

| 阶段 | 目标版本 | 周期预估 | 核心目标 | 关键变更（相对初版） |
| :--- | :--- | :--- | :--- | :--- |
| **阶段 1：轻装正式版收口** | `v0.1.0` | **1 周** | 稳定摘 `-rc`、补齐社区首发转化与样本入口 | 移出检查更新与 Tap；前置 `DEVICES.md`、抓包模板与演示素材；标注 `x86_64` 未实跑 |
| **阶段 2：分发与排障补齐** | `v0.1.1` | **1–1.5 周** | 轻量检查更新、脱敏诊断包、自建 Homebrew Tap | 落实 `ETag`/限流静默/SemVer；采用 Homebrew 7.0 `postflight_steps` 自动去 quarantine + 强制 `sha256` + `brew trust` |
| **阶段 3：架构防膨胀** | `v0.2-prep` | **1–1.5 周** | 拆状态所有权（非纯 `+Extension`）+ 补纯 Swift `testTarget` | 纳入 `xiaomi_mma.rs` 与 `MenuBarPopoverView.swift`；`engine.rs` 引入 Fake Clock |
| **阶段 4：未配对技术门控** | `Phase 0 Spike` | **3–5 天** | 独立跑完 3 条红线 + 9 项真机验证，输出 Go/No-Go | 从 `v0.2.0` 排期中解耦，避免按最乐观路径写死周期 |
| **阶段 5：聚焦核心增量** | `v0.2.0` | **3–5 周** | 小米一键直配（Phase 1）+ 社区回传主力机型适配 | 冻结无真机 Bose 骨架；砍掉 Phase 2/3；弹窗位置降级为预设/社区 PR |
| **阶段 6：长期演进** | `v0.2.x / v0.3+` | 持续 | 电池分析 V2、样本驱动的新品牌、声明式驱动、重评 D1 | 电池 V1 先跑满 2–4 周样本并补 `schema_version` |

---

### 阶段 1：`v0.1.0` 正式版收口（1 周，以稳定发版与冷启动转化为唯一目标）

**必须完成：**
1. **仓库与文档对齐**：
   - 提交 `docs/unpaired-proximity-pairing-research.md`；清理 `design/` 下的 `.zip` 文件并决定 `design/` 进 `.gitignore` 或整理入库；
   - 更新 `docs/roadmap.md` 基线，并在 `CHANGELOG.md` 切出正式 `v0.1.0` 变更记录；
   - 在 Release 说明与 README 中如实标注 `arm64 verified / x86_64 community-tested`。
2. **社区转化与样本飞轮入口（前置自原 v0.2）**：
   - 拆出 **`DEVICES.md`**：顶部置顶急需样本清单（`AirPods Pro / 4 (ANC)`、`Bose`、更多小米/Redmi 机型），写明固件版本与功能实测状态；
   - 复查既有 GitHub Issue Form（`.github/ISSUE_TEMPLATE/device_support.yml`，已存在，无需新建 `device-submission.yml`）：确认必填项精简、拖拽 `lidpop-capture` 脱敏包指引清晰且明示自动脱敏边界；
   - **本阶段顺手包含电池最小止血（1A）**：拦截极端速率（`>80%/h` 或 `<5m`）、隐藏短会话、修正单耳中途入盒起止电量、双耳样本 `<3` 次不弹红字、时间线切段防刺线与 X 轴防截断，大改版留到 `v0.1.1`；
   - **README 首屏转化优化**：补强「只切输出不动麦克风」核心痛点展示与竞品对比表（AirBuddy 3 / ToothFairy / LidPop），并针对决策 D1（ad-hoc 签名）把 `xattr -cr` 写成透明的 3 行预期说明 + `SHA256SUMS` 校验入口。
3. **`/Applications` 正式回归与版本一致性**：
   - 核对 `Cargo.toml`、`Info.plist` 与 Git Tag 版本一致；
   - 在 `/Applications/LidPop.app` 完成 3 款真机（Beats Studio Pro / Redmi Buds 5 Pro / AirPods 2）回归、休眠唤醒自愈、单实例防降级、开机自启重启拉起，以及电池采集 V1 连续 24h 运行稳定性检查。

**Non-Goals（本阶段明确不做）：**
- 不引入新功能代码（检查更新、Homebrew Tap、未配对配对、大规模重构均不阻塞 `v0.1.0`）。
- 不承诺 Apple Developer 公证、Bose / AirPods Pro 降噪兼容性或 Intel Mac 全量回归。

**验收标准（DoD）：**
- `git status` 干净，CI 全绿；全新 `/Applications` 安装按 README 步骤（含 `xattr -cr`）一次启动成功；
- 3 款真机连续运行 ≥24h 无内存泄漏、无菜单栏卡死、电池 JSONL 存储体积可控且异常断连不产生脏数据；
- `DEVICES.md`、`device-submission.yml` 与 `SHA256SUMS` 随 `v0.1.0` 同步上线。

---

### 阶段 2：`v0.1.1` 分发与排障补齐（1–1.5 周）

1. **轻量检查更新（GitHub Releases API）**：
   - 必须使用 `If-None-Match`（`ETag`）条件请求降低未认证 IP 限流（60 req/hr/IP）压力；尊重 `x-ratelimit-reset`，遇 `403/429/404` 或断网**静默失败**不弹窗打扰；
   - 仅限手动触发或低频（如每日 1 次）后台检查；使用严格 SemVer 比较（剥离 `v` 前缀，正确处理 `0.10.0 > 0.2.0` 及 `-rc.x` 预发布语义，默认只提示稳定版）。
2. **一键导出脱敏诊断包（Privacy by Design）**：
   - 菜单栏日志抽屉旁提供导出入口，打包：脱敏日志、App/macOS 版本、蓝牙授权与会话状态、设备能力快照；
   - **强制脱敏清单**：完整蓝牙 MAC（仅保留前 3 字节 OUI 或加盐短哈希）、用户自定义设备名、`/Users/<name>` 用户名路径、原始 BLE 广播 payload 及序列号；导出前展示包含文件与脱敏摘要，并配自动化脱敏单测断言。
3. **自建 Homebrew Tap（`mawag/homebrew-lidpop`，标注 D1 限制）**：
   - 严格适配 2026 年 Homebrew 6+ / 7.x 规范：**严禁使用已废弃移除的 `--no-quarantine`**，也不再使用已弃用的 Ruby `postflight` 块；
   - 在 Cask 中使用 Homebrew 7.0 声明式 **`postflight_steps`** 自动精准清除 `com.apple.quarantine`（`run "/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", "#{appdir}/LidPop.app"]`），实现安装与后续 `brew upgrade` 免手动敲 `xattr`；
   - **安全底线**：Cask **必须固定精确 `sha256`（严禁 `:no_check`）**，Release CI 更新 Cask 时同步校验写入；
   - **透明告知**：`caveats` 与 README 如实写明 (1) 首次添加第三方 Tap 需执行 `brew trust mawag/lidpop`；(2) 因未购买 Apple 开发者证书，安装/升级时会自动移除 `com.apple.quarantine`；(3) `brew upgrade` 若导致 ad-hoc 签名标识变更，macOS 仍可能提示重新确认蓝牙权限（由现有权限引导与重启探针兜底）。
4. **社区响应与轻量化安全自动化**：
   - 顺手接入低噪音的 Dependabot（monthly + grouped）与 `cargo-deny`；
   - 48–72 小时内响应首批 `device-submission` 抓包 Issue 并打标签流（`needs-capture` → `capture-received` → `device-verified`）。

**验收标准（DoD）：**
- 更新检查通过 `ETag` 命中、`403/429/404` 静默降级、SemVer 边界单测；
- 诊断包脱敏自动化单测 100% 断言不含原始敏感串；
- 自建 Tap 在干净 macOS + 最新 Homebrew 环境下实测 `brew trust` → `install` → `upgrade` 自动清除 `com.apple.quarantine` 并一次启动通过，且 Cask `sha256` 与 Release 产物一致、`brew audit --cask` 无 `postflight` 弃用告警。

---

### 阶段 3：`v0.2-prep` 架构防膨胀与测试护栏（1–1.5 周）

在独立分支完成结构整理，**先建测试护栏再渐进拆分**，不与高风险新功能混改：

1. **Swift 侧纯逻辑抽离与 `testTarget`**：
   - 在 `Package.swift` 中拆出不依赖 `LidPopFFI` 和蓝牙硬件的纯逻辑 target（如 `LidPopLogic`），抽象 `EngineClientProtocol`、`AudioRoutingProtocol`、`ClockProtocol` 将 UniFFI 胶水限制在薄 Adapter 内；
   - 新增 `testTarget`，优先覆盖 SemVer 更新比较、诊断脱敏、本地皮肤回退链、语言切换与状态机迁移；macOS CI 增加 `swift test` 与 UniFFI 绑定生成一致性检查。
2. **拆状态所有权（禁止仅拆 `+Extension`）**：
   - 将 `AppState.swift`（108 KB）拆为独立 Store/Coordinator，让 `AppState` 退化为薄装配层，消除 macOS 13 `ObservableObject` 的整树无效重绘：
     - `BluetoothSessionCoordinator`（连接、休眠卡死自愈、离场状态）
     - `AudioOutputController`（只切输出不动麦克风、CoreAudio 桥接）
     - `BatteryTelemetryStore`（电池采样、分析视图状态与导出）
     - `PopupFlowCoordinator`（弹窗生命周期、动效与转正）
     - `PreferencesStore`（设置、语言、皮肤、开机自启）
   - 同步拆分 `MenuBarPopoverView.swift`（46.3 KB）为独立子视图，将业务逻辑与状态派生移出 `body`。
3. **Rust 侧核心热点与数据版本化**：
   - 拆分 `engine.rs`（55.7 KB）为 Sans-I/O 子模块（如 `engine/proximity.rs`、`engine/session.rs`，为后续 `pairing_gate.rs` 留干净接口），引入注入时钟（Fake Clock）单测离场 ≥15s 与休眠探测时序；
   - 拆分 `xiaomi_mma.rs`（74.6 KB）为 `frame.rs`（TLV/CRC 纯函数）、`auth.rs`（双向鉴权）、`commands.rs`（能力语义映射）、`session.rs`（RFCOMM 状态）；
   - 为 `battery/store.rs` 的 `meta.json` / `summary.json` / 采样记录补充 `schema_version` 与 `serde(default)` 兼容单测，为未来电池分析 V2 铺路。

**验收标准（DoD）：**
- `AppState.swift` 降级为薄装配层，核心状态拆入 ≥4 个独立 Coordinator/Store；
- `swift test` 与 Rust 95+ 单测、UniFFI 绑定一致性校验在 CI 全绿；
- 电池 V1 → V2 `schema_version` 向后兼容单测通过；排查并记录 `liblidpop_ffi.a` Release 体积基线。

---

### 阶段 4：未配对极近场配对 `Phase 0 Spike`（3–5 天，独立 Go/No-Go 门控）

**不与 `v0.2.0` 开发排期绑定**，先用 `scripts/capture-device.sh` 与 `scripts/probe-macos-bt.swift` 跑完 `docs/unpaired-proximity-pairing-research.md` 中的 **3 条红线 + 9 项真机清单**：
- **红线 A（SSP Just Works 静默性）**：实测 `IOBluetoothDevicePair` 对无屏耳机是否强制弹出确认框或报 `kIOReturnError`；
- **红线 B（Apple `0x00` 载荷与生态影响）**：确认 AirPods 配对态载荷及直配对 iCloud / `'lstm'` / `IOPS` 的影响；
- **红线 C（小米 `0xFD2D b[5]` 配对位与负样本）**：确认配对态掩码及已配对开盖/充电/戴耳负样本零误触发。

**退出与降级决策（Exit Criteria）：**
- **Go（红线 A + C 均通过）**：按原方案启动 `v0.2.0` 小米一键直配（Phase 1）；
- **Fallback（红线 A 失败或不稳定）**：砍掉应用内自动直配承诺，降级为「检测到待配对耳机 → 弹出引导卡片 + 一键打开系统蓝牙设置 + 连接后自动转正」；
- **No-Go（负样本误触发率无法收敛）**：暂停未配对弹窗方向，将 `v0.2.0` 精力全部投入社区机型适配与体验打磨。

**验收标准（DoD）：**
- 9 项清单逐项留档日志与 `PASS / FAIL / FALLBACK` 书面结论；
- 至少完成 2 小时混合环境负样本扫描（周围他人 BLE 设备 + 已配对耳机正常使用），误弹次数 = 0。

---

### 阶段 5：`v0.2.0` 聚焦核心增量（3–5 周，单主线 + 样本驱动）

1. **核心差异化单点：未配对极近场配对 Phase 1（仅小米闭环，默认关闭 Opt-in）**
   - 落地 `PairingSignal`、五重门禁（含全局 60s 限流 + ≥3 陌生源 15 分钟熔断）、`PendingPairingSuppression` 原子交接令牌、隐私安全内存退避；
   - 落地独立常驻 RunLoop 线程版 `BluetoothPairingBridge` 与事件驱动后置管线；UI 提供一键关闭开关与分段进度/取消流。
2. **社区回传主力机型适配（最高留存杠杆）**
   - 优先消化通过 `device-submission` 回收的 **AirPods Pro / Pro 2 / AirPods 4 (ANC)** 降噪校验与更多小米/Redmi 机型样本；
   - 在应用内对未完全适配的已连接耳机增加克制入口：「暂未完全适配 · 导出脱敏抓包帮我们支持」，闭环样本飞轮；
   - 适配完成后在 `DEVICES.md` 与 Release Notes 中 `@贡献者` 致谢。
3. **轻量化体验与社区协作**
   - **弹窗位置预设**：降级为 3–4 个安全预设位置（底部居中 / 顶部居中 / 右上角 / 菜单栏下方，避开刘海与 Dock），可直接拆出作为 `good first issue` 吸引外部 PR；
   - **菜单栏演示模式**：降级为 `#if DEBUG` 内部录屏/截图开关，不进入正式版 UI。

**Non-Goals（明确移出 `v0.2.0`）：**
- **不做无真机的 Bose BMAP 离线骨架与 HalBridge 多端点探测**（改为样本驱动：收到社区真实抓包或真机到位后再立项）；
- **不做未配对配对 Phase 2（苹果设置引导）与 Phase 3（Fast Pair / Swift Pair）**（Phase 2 视精力放 `v0.2.x`，Phase 3 放 `v0.3+`）。

**验收标准（DoD）：**
- Phase 1 小米一键直配（或经 Spike 确定的 Fallback 方案）在 Redmi Buds 5 Pro 上实测通过并附录屏，支持设置页一键关闭回滚；
- 基于社区回传样本至少推进 1 款新主力机型进入真机验证状态；
- 释放 2–3 个清晰边界的 `good first issue`。

---

### 阶段 6：`v0.2.x / v0.3+` 长期演进（按数据与反馈触发）

- **电池分析 V2**（触发条件：V1 积累 2–4 周多台真机样本后再启动）：识别短暂停音与多点连接假待机、充电盒补电消耗比与静置漏电监测、换耳/换电池旧基线归档、曲线悬停明细、`lidpop-cli battery` 离线诊断。
- **样本驱动的新品牌扩展**：Bose（拿到真机/抓包后再落 BMAP 与多端点探测）→ Sony / Huawei / Samsung。
- **声明式驱动 `driver/declarative.rs` 正式化**：待 Apple / Xiaomi / Bose 至少 3 类真实协议跑通后再定稿 JSON Schema，避免过早抽象。
- **跨平台壳与决策 D1 重评**：基于 `v0.1` → `v0.2` 周期的下载量、安装流失反馈与社区活跃度，决定是否购买 Apple Developer 账号做公证（重评 D1），以及是否投入 Windows / Linux 壳。

---

## 4. 三路交叉评审意见裁决记录

| 评审维度 | 核心意见 | 核验与裁决 | 落地位置 |
| :--- | :--- | :--- | :--- |
| **产品 / 风险** | 检查更新与 Homebrew Tap 不应阻塞 `v0.1.0`；需前置 `DEVICES.md`、抓包模板与演示素材 | **采纳（P0）** | `v0.1.0` 瘦身，检查更新/Tap 移至 `v0.1.1` |
| **风险审计** | Homebrew 2026 年已移除 `--no-quarantine` 且 Homebrew 6+ 强制 `brew trust`；GitHub API 需 `ETag` + 限流静默 + SemVer | **采纳（P0）并细化** | 阶段 2 落实 `postflight_steps` 自动移除 `com.apple.quarantine` + 强制 `sha256` + 透明告知 + `brew trust` |
| **三方共识** | 无 Bose 真机时写 BMAP 离线骨架与单样本 HalBridge 多端点探测是高风险死代码 | **采纳（P0）** | 冻结并移出 `v0.2.0`，改为样本驱动触发 |
| **三方共识** | 未配对配对 Phase 0 是硬性 Go/No-Go 门控，1–2 天过乐观；`v0.2.0` 砍掉 Phase 2/3 | **采纳（P0）** | 独立为 3–5 天 Spike + 降级预案；`v0.2.0` 仅留 Phase 1 |
| **架构评审** | `AppState.swift` (108 KB) 仅拆 `+Extension` 治标不治本；补拆 `xiaomi_mma.rs` 与 `MenuBarPopoverView.swift`；先抽纯 Swift 逻辑再建 `testTarget` | **采纳（P0）** | 写入阶段 3 独立 Store/Coordinator + `LidPopLogic` 拆分方案 |
| **架构 / 风险** | 诊断包必须先定义隐私脱敏边界；电池 JSONL 需补 `schema_version` | **采纳（P1）** | 核查 `battery/store.rs` 确无版本号，分别写入阶段 2 与阶段 3 |
| **架构评审** | `liblidpop_ffi.a` (176 MiB) 是否污染 Git 仓库 | **核查后部分修正** | 实测 `.gitignore` 已排除 `platforms/macos/Libs`，未进 Git 历史；仅保留 Release 体积排查基线 |
| **风险审计** | 明确标注 `x86_64` 未实跑，且每阶段补齐 Non-Goals 与可量化 DoD | **采纳（P1）** | 写入各阶段 Non-Goals、DoD 与发布声明 |
