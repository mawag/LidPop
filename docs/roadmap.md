# LidPop 路线图与待办跟进

> 现状基线：`v0.1.0-rc.3` 之后（`main` 分支已合入 PR #1～#16、电池分析最小止血与 `DEVICES.md`），Rust 单元测试全绿（`cargo clippy -- -D warnings`、`cargo fmt`、`check-i18n.py` 均通过）。
> 基线核对日期：2026-12-29。配套规划与调研：[阶段规划](project-plan-2026-12.md) · [电池分析重设计](battery-analytics-redesign.md) · [未配对近场配对调研 v2](unpaired-proximity-pairing-research.md) · [设备兼容清单](../DEVICES.md)。做完一项就把 `[ ]` 改成 `[x]`，顺手写上日期或 PR 号。

**状态（2026-12-18）：P0 全部完成，P1 已完成大半（PR #1～#12），现处于发版收口、真机校准与品牌扩展阶段。**

整体思路只有一句话：先把已有东西收拾体面（P0），再让普通用户装得上、社区贡献得动（P1），最后才去啃协议和签名这些硬骨头（P2）。

### 近期进展快照（PR #5～#12 及收口补丁，尚未打进新 Release tag）

- **PR #5（2026-12-10）**：补齐离场软回收、菜单栏重开刷新与降噪状态实时同步；增加日志分级与 Rust 引擎日志汇入；确认离场静默阈值不低于 15 秒（D3），沉淀排查记录。
- **PR #6（2026-12-11）**：支持 arm64 + x86_64 通用二进制与 DMG 拖拽安装包，Release 同时出 DMG、Zip 与 SHA256。
- **PR #7（2026-12-11）**：Release 改为先生成草稿，真机验收后再手动发布。
- **PR #8（2026-12-11）**：CI / Release Actions 升级到 `checkout@v7` 与 `action-gh-release@v3`。
- **PR #9（2026-12-11）**：接入新版四段式阻尼弹簧开盖动画（移除悬停视差与假设备兜底）；修复蓝牙休眠恢复断扫与未知设备猜成 Apple 的问题；新增零依赖单文件脱敏采集工具 `lidpop-capture` 与适配文档 `docs/add-a-device.md`；补齐 Bose BMAP 协议调研 `docs/bose-protocol-research.md`。
- **PR #10（2026-12-11）**：弹窗升级浮光磁悬与声学共振动效，接入本地皮肤热加载链（内置目录 → 本地皮肤 → 矢量回退）；修复菜单栏附近广播展开裁切，优化日志抽屉与设备管理布局。
- **PR #11（2026-12-17）**：macOS 界面与 `lidpop-capture` 补齐中英双语及应用内实时切换，新增 `scripts/check-i18n.py` CI 门禁，优化英文模式设置页排版。
- **PR #12 及收口补丁（2026-12-17）**：去掉空壳默认皮肤改为纯矢量，菜单栏新增蓝牙关闭/未授权引导与授权后重启探针；拆分 `SettingsView.swift` 到 `Settings/` 目录并同步文档；修复从英文切回中文后设置页部分卡片、下拉框与头戴式电量卡未刷新的问题。
- **AirPods 真机校准与原生架构（2026-12-18）**：Apple/Beats 全面切到系统原生优先与 `productId` 能力真源；底层过滤非耳机已配对蓝牙设备；完成 AirPods 2 开合盖字节校准、`IOPSCopyPowerSourcesByType` 零猜测 UUID 自动绑定、实时连接弹窗、外设电源 Darwin 通知驱动电量刷新，并统一读取系统 `getDisplayName` 对齐 AirPods 设备名；补全 AirPods 4 / 4 (ANC) 型号定义。
- **小米 RCSP 协议收口与电池采集 V1（2026-12-22）**：彻底移除基于设备名的猜配逻辑，补全小米通用 RCSP 协议、降噪档位控制与非通用方言隔离（`29bc090` / `6aae3f1` / `630e48a`）；落地纯 Rust 本地电池数据采集与分析 V1（`3d7715f`），补齐 Apple IOPS 原生充电位与 CoreAudio 音频活跃检测，上线独立 `Swift Charts` 分析窗口、分工况实测续航、双耳均衡度和个人基线留存趋势。

## P0：低成本、立刻见效

- [x] **修掉 5 类 Clippy 告警**（2026-12-10，`-D warnings` 下零告警）
  涉及 `engine.rs`、`config.rs`、`driver/aap.rs`、`driver/*_mma.rs`。
  现状：`filter_map` 遇 Err 会死循环、Default 后字段赋值、循环变量只用于索引、可折叠的 `if`、手写字符比较。
- [x] **跑一遍 `cargo fmt`，单独一个 commit**（2026-12-10，涉及 16 个文件）
  现状 `cargo fmt --check` 有 139 处差异。格式化的 diff 会很大，一定要和功能改动分开提交，不然后面没法 review、也不好 blame。
- [x] **CI 把门禁锁死**（2026-12-10，PR #1 上两个 job 均通过）
  `.github/workflows/ci.yml` 加 `cargo fmt --check` 和 `cargo clippy ... -- -D warnings`。必须排在前两项之后，否则 CI 当场变红。
- [x] **固定 Rust 工具链**（2026-12-10）
  新增 `rust-toolchain.toml`（1.96.0），CI 和 Release 都用 `rustup toolchain install` 读它，版本只维护一处。升级时改这一个文件，并确认 `clippy -D warnings` 仍然零告警。
- [x] **App 图标**（2026-12-10）：源文件 `platforms/macos/Resources/AppIcon.svg`（Midnight 主题），`scripts/generate-app-icon.sh` 生成 `AppIcon.icns`（只用系统自带工具），`Info.plist` 已加 `CFBundleIconFile`，构建脚本会拷进 `.app`。
  生成时按 Apple 图标模板套了圆角并留边，因为 macOS 13～15 不会给方形图标自动套圆角。
  另外 3 套配色（Titanium / Studio / HiFi）、运行时切换图标、菜单栏单色模板图标这次没做：切换图标要用 `NSWorkspace.setIcon(forFile:)` 往 `.app` 里写文件，可能破坏 ad-hoc 签名（没实测）；菜单栏现在是 `MenuBarExtra` 加电量角标，换图标是另一个设计决定。
- [x] **开机自启**（2026-12-10）：`LoginItem.swift` 封装 `SMAppService.mainApp`，开关在设置页底部栏，状态直接读系统。
  2026-12-10 真机验证：ad-hoc 签名下勾选后系统状态直接变 `enabled`，不需要再去系统设置里允许；取消勾选后变回 `disabled`。
  还没验证的：重启后是否真的自启，以及从 `/Applications` 安装（而不是 `target/`）时的表现。「需要允许」的橙色提示分支这次没触发到。
- [x] **README 加演示**（2026-12-10）：放了一段弹窗 GIF（`docs/assets/popup-demo.gif`，约 1.1 MB），展示 3D 展开、电量和降噪模式。
  菜单栏面板这段没录：面板里会列出周围真实设备的名称和蓝牙地址，不能进公开仓库。要补的话得先给面板加一个演示模式，用假设备数据。
  弹窗用的是「测试弹窗」，数据是真实的 Beats Studio Pro 型号和电量；录制时在弹窗后垫了浅灰渐变，避开了壁纸和第三方窗口。背景选浅灰是因为弹窗是毛玻璃，蓝紫或深色背景会让绿色标签、电量条发灰发闷，重录过一次。
- [x] **英文 README**（2026-12-10）：英文做主 `README.md`，中文挪到 `README_zh.md`，互相有切换链接。`docs/` 下的文档仍是纯中文，英文版里已标注。
- [x] **补社区文件**（2026-12-10）：`CHANGELOG.md`、`SECURITY.md`（指向 GitHub 私密漏洞上报，仓库里已开启）、`CODE_OF_CONDUCT.md`、`.github/PULL_REQUEST_TEMPLATE.md`。
- [x] **`.github/ISSUE_TEMPLATE/config.yml`**（2026-12-10）：咨询类问题导到 Discussions，漏洞导到私密上报。仓库已开启 Discussions。
- [x] **设置页「保存并热更新」改叫「保存」，成功后自动关窗**（2026-12-10，PR #3）：失败时窗口保留，底部红字说明原因，成功和失败两条路径都在真机上看过。

**P0 遗留，不阻塞 P1，有空再补：**
- 开机自启：重启后是否真的自启、从 `/Applications` 安装时的表现、「需要允许」提示分支，这三点还没验证。
- 菜单栏面板的演示 GIF：要先给面板加一个用假设备数据的演示模式，不然会把周围真实设备的名称和蓝牙地址录进去。
- App 图标的另外 3 套配色、运行时切换、菜单栏单色图标，见上面“App 图标”一条的说明。

## P1：v0.1.0-rc.2 → v0.2 里程碑，打通普通用户和社区贡献

### 发版收口（近期优先，目标 `v0.1.0-rc.2` / 公开预览版）

- [x] **内置默认皮肤收口**（2026-12-17）
  定了走矢量：删掉空壳 `Resources/Skins/default/skin.json`，`HeroSkinManager` 的 `default` 直接就是矢量造型，皮肤列表不再单列「经典矢量」，占位回退提示一并去掉；旧偏好里存的 `vector` 启动时迁移到 `default`。回退链简化为「本地皮肤 → 矢量」，`docs/skins.md`、`docs/architecture.md` 已同步。
  以后真有合规的无商标渲染图，走本地皮肤目录就能挂上，构建脚本里拷贝 `Resources/Skins` 的逻辑也还留着。
- [x] **同步 README 与最新动效/皮肤能力**（2026-12-17）
  中英 README 删掉「悬停 3D 视差」「点击 360° 翻转」，改成四段阻尼开盖、声学脉冲和重播按钮；新增本地皮肤、中英双语两条，蓝牙权限说明里补了面板跳转入口。
- [x] **蓝牙权限与关闭态引导**（2026-12-17）
  btleplug 的 `CentralState` 只有开 / 关 / 未知，分不出未授权，所以没改 `ble.rs`，改在 Swift 侧新增 `BluetoothAvailabilityMonitor`（只读 `CBCentralManager`，不扫描，关掉系统自带的开蓝牙弹框）。菜单栏列表区顶部出引导卡（放在定高区域内，面板总高不变），关闭态跳蓝牙设置，未授权跳「隐私与安全性 → 蓝牙」；顶栏状态点变琥珀色。启动时因没授权导致扫描失败的，蓝牙恢复可用后自动重试 `start()`。
  授权后没重启的情况：实测在系统设置里补开权限后，进程内的 `CBManager.authorization` 和 CoreBluetooth 状态都不会变，重建 `CBCentralManager` 也没用，只能重启。所以每次点开面板、当前又是未授权时，用 `--probe-bluetooth-authorization` 参数拉起自己的可执行文件当探针（`App.init` 里读完授权就 `exit`，不建界面），探针读到已允许就把提示切成「蓝牙权限已开启，重启后生效」+「立即重启」（用 `NSWorkspace.openApplication` + `createsNewApplicationInstance` 先拉起新实例，回调成功后再退出当前进程；最初写的「子进程等退出再 `open`」不行，App 退出时子进程会被系统一并清掉）。
  遗留：真机只验证了编译和零警告；关蓝牙、撤销授权、授权后免重启恢复 / 一键重启这几条路径，还要在 `/Applications` 安装版上点一遍。
- [x] **`/Applications` 实机回归并发布 `v0.1.0-rc.2`**
  PR #9～#12 及发版收口补丁尚未打新 Release tag。挂载 DMG 装进 `/Applications` 验证开机自启重启拉起（含 `requiresApproval` 分支）、关蓝牙 / 撤销授权 / 一键重启引导、中英来回切换后设置页卡片与下拉框刷新，以及 x86_64 实机冒烟后，发一版新预发布，把 `lidpop-capture-macos-universal` 同步放给社区。
- [x] **拆分 `SettingsView.swift`**（2026-12-17，工程防膨胀）
  原 1,059 行拆到 `Sources/LidPopApp/Settings/`：`SettingsView.swift`（窗口、保存与底栏，217 行）、`SettingsProximityCards.swift`（近场校准：信号监测、阈值、弹窗节奏）、`SettingsGeneralSection.swift`（通用偏好与开机自启）、`DeviceManagerSheet.swift`（绑定与忽略）、`SkinAppearanceCard.swift`（皮肤与单机外观）。纯搬运，视图结构和状态归属不变，只把「暂停读数」的快照状态挪进了监测卡片自己。

### 已完成

- [x] **Release 出 Universal Binary**（arm64 + x86_64，2026-12-11，PR #6）
  `build-macos.sh --universal` 把 Rust 静态库和 Swift 可执行文件各按两个架构编一遍，再用 `lipo` 合起来。两个架构的 Rust 编译目标写在 `rust-toolchain.toml` 里，rustup 会自动装。Release 和 CI 都用这个参数，CI 里还会检查产物确实包含两个架构，Intel 那一半编不过的话在 PR 阶段就能发现。产物改名为 `LidPop-macos-universal.dmg` / `.zip`。
  遗留：手头没有 Intel Mac，本机也没装 Rosetta，x86_64 那一半只确认了能编译链接、架构和最低系统版本（13.0）都对，还没实际跑过。Xcode 已经提示 x86_64 被标为过时，哪天 Apple 彻底不支持了再说。
- [x] **DMG 安装包**（2026-12-11，PR #6）
  `scripts/build-macos.sh --dmg`（已合并原 `build-dmg.sh`）用系统自带的 `hdiutil` 把 `target/LidPop.app` 打成 DMG（文件名按 App 架构自动取，通用版是 `LidPop-macos-universal.dmg`），里面放 App 和指向 `/Applications` 的链接，打开后直接拖进去。Release 同时上传 DMG 和 Zip，各带一份 SHA256，Zip 暂时保留。
  DMG 不解决 Gatekeeper：下载的 DMG 带隔离标记，拖出来的 App 也会带上（本机 macOS 27.2.1 实测确认），所以 ad-hoc 签名下还是要执行 `xattr -cr`，见 D1。
- [x] **单文件脱敏采集工具与适配引导**（2026-12-11，PR #9）
  已先推出零依赖通用单文件工具 `lidpop-capture-macos-universal`（源码 `scripts/lidpop-capture.swift`，支持中英双语，自动完成蓝牙探测、动作引导录制、脱敏与打包 `.zip`），并配套 `docs/add-a-device.md`。进阶用的 `lidpop-cli sanitize` 保留在下文作为可选补充。

### 待推进（v0.2 核心项）

- [ ] **AirPods 系列实机校准与新型号补全**（进行中）
  2026-12-18 已完成 AirPods 2 实机校准（`[8]` bit3/低 3 位开合盖状态机、在盒门槛避免戴耳误判、`IOPSCopyPowerSourcesByType` 自动绑定精确 UUID、1% 系统电量与连接弹窗），并补全 `AirPods 4`（`0x1920`）与 `AirPods 4 (ANC)`（`0x1B20`）定义。待补真机验证：AirPods Pro / Pro 2 / AirPods 4 (ANC) 的 CoreAudio `'lstm'` 降噪与自适应模式切换、AirPods Max (USB-C) 与 Beats Solo 4 新型号，以及多机型脱敏回放样本。
- [ ] **Bose 驱动落地（优先排在四品牌最前）**
  调研已完成（见 `docs/bose-protocol-research.md`，2026-12-11），确认 BMAP `GET/SETGET/START` 免云端鉴权、支持 RFCOMM 与新款 BLE GATT `0xFEBE`。待选一副 Bose 耳机补齐实机验证与回放 fixture 后实现驱动。
- [x] **电池数据采集与分析 V1**（2026-12-22，`3d7715f`）
  纯 Rust 按月分片 JSONL + `summary.json` 本地存储（零 C 依赖），结合 Apple IOPS 充电位与 CoreAudio 音频活跃态，提供独立 `Swift Charts` 窗口查看电量曲线、分工况实测续航、TWS 双耳均衡度、个人基线留存趋势（不编造绝对健康度百分比），支持排除异常会话、重置基线与 CSV / JSON 导出。
- [ ] **电池分析 V2（真机校准与充电盒健康）**
  等 V1 积累多周真机样本后推进：短暂停音与双连（Multipoint）假待机识别、充电盒补电消耗比与静置漏电监测、换耳/换电池后的旧基线里程碑归档、曲线悬停明细及 `lidpop-cli battery` 离线回放诊断。
- [ ] **导出诊断包**：菜单栏加“导出诊断信息”，打包脱敏日志、系统版本、蓝牙设备能力快照。
- [ ] **`lidpop-cli sanitize` 子命令**（进阶补充）：按设备过滤，自动哈希替换 MAC、设备名等敏感字段，补齐 CLI 单独录制时的脱敏路径。
- [ ] **弹窗位置可配置**（2026-12-10 提出）
  现状：已支持屏幕选择（`PopupScreenMode`：活跃 / 主屏 / 鼠标所在），但 `PopupWindowController.computeFrame` 写死在可见区域水平居中、距底部 48pt。
  想要的效果：设置页可以选屏幕内弹出位置，并支持相对某个参照物定位。待定的几个点：
  - 锚点：屏幕九宫格（上/中/下 × 左/中/右），外加「菜单栏图标下方」「鼠标附近」。
  - 偏移：距屏幕边缘的边距，默认保持现在的 48pt。
  - 动画方向要跟着变：现在是从下往上滑入、往下滑出，放到顶部时要反过来。
  - 要避开刘海屏和 Dock，沿用 `visibleFrame`。
  - 设置存 `UserDefaults`，和 `PopupScreenMode` 放在一起；先做九宫格，其余看反馈。
- [ ] **菜单栏演示模式**：用假设备数据支持干净截屏/录屏，补齐 README 菜单栏展示素材，避免暴露真实设备名与蓝牙地址。
- [x] **设备兼容清单**：拆出 `DEVICES.md`（2026-12-29），顶部置顶最急需的真机抓包样本，标明各机型当前实测状态，并在中英文 README 中互链。
- [ ] **自建 Homebrew tap**（`brew install --cask mawag/lidpop/lidpop` 这类形式）。
  受决策 D1 影响：官方 homebrew-cask 不收过不了 Gatekeeper 的应用，所以只能自建 tap，且用户首次运行仍要处理 Gatekeeper 提示。cask 可以直接指向 Release 里的 DMG。tap 的具体写法落地时再核对 Homebrew 当时的文档。
- [ ] **检查更新**：只做轻量版，调 GitHub Release API 比对版本号，发现新版就提示并跳转下载页。不接 Sparkle（见 D1）。
- [ ] **公开 Roadmap，给合适的任务打 `good first issue`**：本文件整理后可直接作为公开版本。GitHub Discussions 已在 2026-12-10 开启。
- [ ] **依赖与安全自动化**：Dependabot（Cargo + GitHub Actions）、`cargo-deny`（许可证和已知漏洞）。

## P2：v0.3+，长期投入

- [ ] **声明式驱动补完**：`driver/declarative.rs` 目前只有 99 行占位，仅按 `company_id + payload_prefix_hex` 匹配型号名，电量、开合盖与控制指令均为空实现，也未接入本地目录 `~/Library/Application Support/LidPop/Drivers/` 热加载。建议等 Apple 校准和 Bose 落地拿到足够多品牌真实样本后再定稿 JSON schema，避免过早抽象。
- [ ] **Apple 签名与公证**（搁置，见 D1）：替换现在的 ad-hoc 签名加 `xattr -cr` 方案。决策变更后再启动。
- [ ] **其余品牌驱动**：华为、三星、索尼（Bose 调研已完成，优先在 P1 推进）。目前仅 `docs/protocols.md` 调研，无协议实现和回放 fixture。
- [ ] **Swift 侧自动化测试**：`Package.swift` 里还没有 `testTarget`。
- [x] **界面多语言**（2026-12-17）：
  - **macOS App 一期**：采用标准 `.lproj`（`en.lproj` + `zh-Hans.lproj`，`Localizable.strings` + `InfoPlist.strings`）实现中英双语与设置页应用内实时切换（跟随系统 / 简体中文 / English），未用 `.xcstrings` 以保留纯 Xcode Command Line Tools 的源码编译能力。同步完成内置扬声器 CoreAudio 传输类型识别（摆脱中文设备名依赖）、结构化 `FfiError` 错误语义映射，以及 CI `scripts/check-i18n.py` 自动校验。
  - **单文件采集 CLI 二期**：`scripts/lidpop-capture.swift` 已完成中英双语化（自动探测 `LIDPOP_LANG` / `LC_ALL` / `LANG` / macOS 系统首选语言，支持 `--lang en|zh` 手动切换），报告 `report.md`、`sanitization-summary.txt` 等同步双语化，保持机器 JSON Schema 100% 不变。
- [ ] **跨平台壳**：Linux / Windows。`lidpop-core` 已经解耦，但目前只有 `platforms/macos`，`driver/aap.rs` 的 L2CAP 路径也没在真机上跑过。

## 已定决策

- **D1（2026-12-10）暂不考虑 Apple Developer 账号。** 暂时不付年费，也不做 Developer ID 签名和公证。
  影响：
  - 继续用 ad-hoc 签名，用户首次运行仍要执行 `xattr -cr`，README 和 Release 说明里要写清楚。
  - 官方 homebrew-cask 从 2026-09-01 起禁用过不了 Gatekeeper 的 cask，所以不提交官方仓库，走自建 tap。
  - 检查更新只做 GitHub Release 版本比对，不接 Sparkle。
  - P2 的“签名与公证”搁置。
  重新评估的时机：用户量上来后，`xattr -cr` 成为明显的流失点时。
- **D2（2026-12-10）英文化先做 README，界面多语言放 P2（2026-12-17 一期、二期均已完成）。** README 英文版已完成（PR #2）；macOS App（`.lproj` + 应用内切换）与单文件采集工具 `lidpop-capture` 均已补齐中英双语；`docs/` 下的长文档暂保持中文。
- **D3（2026-12-10）离场静默阈值不低于 15 秒，不再逐设备调参。** 依据是蓝牙广播间隔上限 10.24 秒加一半余量，真机日志里 Beats Studio Pro 戴着时最大间隔 10.2 秒。引擎里取 `max(配置值, 15s)`，旧配置里的 7 秒也不会再踩坑。
  完整的排查过程、数据和遗留问题见 [popup-false-trigger.md](popup-false-trigger.md)。
  遗留：想让"已连本机、一直在用"的设备完全不依赖静默判断，需要用系统连接状态变化当离场事件。独立评审指出两个前提还没验证：一是戴着时系统连接状态会不会抖动（已加 3 秒采样日志收集数据），二是引擎里没法把已配对的蓝牙地址对应到 BLE 设备（Apple 驱动 `classic_mac` 为 None，现有名字匹配改名后失效）。数据采集后再决定要不要做。

## 需要先拍板的事项

这几项不是写代码能解决的，会卡住后续进度：

1. **AirPods 真机**：校验需要有设备，并且能边开合盖边抓包。没有设备的话，这项只能靠社区贡献样本。

## 变更记录

- 2026-12-10：初版，基于 v0.1.0 现状整理。
- 2026-12-10：固定 Rust 工具链；新增决策 D1（暂不考虑 Apple Developer 账号），同步调整 Cask、检查更新、签名公证三项。
- 2026-12-10：P0 全部完成（PR #1～#4：lint 与 CI 门禁、工具链固定、开机自启、社区文件、英文 README、App 图标、设置页保存按钮、弹窗演示 GIF）。新增决策 D2；Discussions 已开启；记录 P0 遗留项。
- 2026-12-10：新增 P1「弹窗位置可配置」；修复弹窗圆角外漏出方形毛玻璃底色的问题。
- 2026-12-10：新增决策 D3（离场静默阈值不低于 15 秒）和排查记录 [popup-false-trigger.md](popup-false-trigger.md)。
- 2026-12-11：完成 P1「DMG 安装包」，Release 改为 DMG 拖拽安装（Zip 保留）；Homebrew tap 拆成单独一项。
- 2026-12-11：完成 P1「Universal Binary」，Release 产物同时支持 Apple 芯片和 Intel，文件名改为 `universal`。
- 2026-12-11：完成 PR #6～#10（DMG 与通用包、Release 草稿流、CI Actions 升级、新版开盖动效与 `lidpop-capture` 单文件脱敏工具、Bose BMAP 调研文档、声学共振动效、本地皮肤机制与菜单栏裁切修复）。
- 2026-12-17：完成 P2「界面多语言（macOS App 一期）」，新增 `en.lproj` / `zh-Hans.lproj` 双语资源、应用内实时语言切换、内置扬声器 CoreAudio 无语言依赖识别、结构化 FFI 错误映射与 `check-i18n.py` CI 门禁。
- 2026-12-17：完成 P2「界面多语言（单文件采集 CLI 二期）」，`scripts/lidpop-capture.swift` 支持自动语言识别与 `--lang en|zh` 参数切换，`check-i18n.py` 与 CI 同步覆盖双语校验（PR #11）。
- 2026-12-17：同步基线统计与 PR #5～#11 进展快照，将发版收口项（内置默认皮肤收口、README 同步、蓝牙权限引导、`/Applications` 实机回归发 `rc.2`、拆分 `SettingsView.swift`）和 P1/P2 优先级整理进路线图。
- 2026-12-17：发版收口完成 4 项（默认皮肤切矢量、README 同步、蓝牙关闭 / 未授权引导、拆分 `SettingsView.swift`），剩 `/Applications` 实机回归与发 `v0.1.0-rc.2`。
- 2026-12-17：合入 PR #12 及切回中文后设置页部分卡片 / 下拉框 / 头戴式电量卡未刷新的修复；补齐 README、架构文档、贡献指南与 PR 模板里的最新代码结构、双语校验门禁、Bose 调研和皮肤规范入口。
- 2026-12-18：Apple 设备改为系统原生优先，过滤非耳机蓝牙设备，完成 AirPods 2 真机开合盖/连接弹窗、外设电源事件驱动电量刷新及系统显示名对齐。
- 2026-12-22：补全小米通用 RCSP 协议与去 `name` 精确识别；落地耳机电池数据采集与分析 V1（`3d7715f`），同步 README、架构文档、更新日志与路线图（95 个 Rust 单元测试通过）。
- 2026-12-29：完成 `v0.1.0` 正式版收口准备——清理旧设计压缩包并将 `design/` 加入 `.gitignore`；纳入阶段规划、电池分析重设计方案与未配对近场配对调研 v2；拆出 `DEVICES.md` 并在 README / Release 模板补齐 `arm64`/`x86_64` 实测说明与 SHA256 校验；落地电池分析最小止血（过滤极短碎片与极端速率、单耳中途入盒保留子区间起止电量、双耳样本 `<3` 次显示观察中、时间线防刺线切段与各耳独立断线、默认隐藏短会话、X 轴防截断与单周引导卡）。
