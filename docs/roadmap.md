# LidPop 路线图与待办跟进

> 现状基线：`v0.1.0` 早期预览版，约 1.13 万行（Rust 6.1k + Swift 5.2k），57 个单元测试通过。
> 基线核对日期：2026-12-10。做完一项就把 `[ ]` 改成 `[x]`，顺手写上日期或 PR 号。

**状态（2026-12-10）：P0 已全部完成（PR #1～#4），现在进入 P1。**

整体思路只有一句话：先把已有东西收拾体面（P0），再让普通用户装得上、社区贡献得动（P1），最后才去啃协议和签名这些硬骨头（P2）。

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

## P1：v0.2 里程碑，打通普通用户和社区贡献

- [ ] **`lidpop-cli sanitize` 子命令**
  按设备过滤，自动哈希替换 MAC、设备名等敏感字段，取代 `docs/add-a-device.md` 里的手动脱敏步骤。做完后同步改这份文档。
- [ ] **导出诊断包**：菜单栏加“导出诊断信息”，打包脱敏日志、系统版本、蓝牙设备能力快照。
- [x] **Release 出 Universal Binary**（arm64 + x86_64，2026-12-11）
  `build-macos.sh --universal` 把 Rust 静态库和 Swift 可执行文件各按两个架构编一遍，再用 `lipo` 合起来。两个架构的 Rust 编译目标写在 `rust-toolchain.toml` 里，rustup 会自动装。Release 和 CI 都用这个参数，CI 里还会检查产物确实包含两个架构，Intel 那一半编不过的话在 PR 阶段就能发现。产物改名为 `LidPop-macos-universal.dmg` / `.zip`。
  遗留：手头没有 Intel Mac，本机也没装 Rosetta，x86_64 那一半只确认了能编译链接、架构和最低系统版本（13.0）都对，还没实际跑过。Xcode 已经提示 x86_64 被标为过时，哪天 Apple 彻底不支持了再说。
- [x] **DMG 安装包**（2026-12-11）
  `scripts/build-macos.sh --dmg`（已合并原 `build-dmg.sh`）用系统自带的 `hdiutil` 把 `target/LidPop.app` 打成 DMG（文件名按 App 架构自动取，通用版是 `LidPop-macos-universal.dmg`），里面放 App 和指向 `/Applications` 的链接，打开后直接拖进去。Release 同时上传 DMG 和 Zip，各带一份 SHA256，Zip 暂时保留。
  DMG 不解决 Gatekeeper：下载的 DMG 带隔离标记，拖出来的 App 也会带上（本机 macOS 27.2.1 实测确认），所以 ad-hoc 签名下还是要执行 `xattr -cr`，见 D1。
- [ ] **自建 Homebrew tap**（`brew install --cask mawag/lidpop/lidpop` 这类形式）。
  受决策 D1 影响：官方 homebrew-cask 不收过不了 Gatekeeper 的应用，所以只能自建 tap，且用户首次运行仍要处理 Gatekeeper 提示。cask 可以直接指向 Release 里的 DMG。tap 的具体写法落地时再核对 Homebrew 当时的文档。
- [ ] **检查更新**：只做轻量版，调 GitHub Release API 比对版本号，发现新版就提示并跳转下载页。不接 Sparkle（见 D1）。
- [ ] **AirPods 系列实机校验**
  `apple.rs` 头部仍标注“偏移与位定义来自社区资料、未实机验证”。要验证左右耳翻转 `flipped`、自适应模式和降噪切换，并补 AirPods 4、AirPods Max (USB-C)、Beats Solo 4 等新型号 ID。每个结论都要有脱敏回放样本。
- [ ] **设备兼容清单**：拆出 `DEVICES.md`（或结构化 JSON），标固件版本和各功能实测状态，别让 README 表格膨胀。
- [ ] **公开 Roadmap，给合适的任务打 `good first issue`**：本文件整理后可直接作为公开版本。GitHub Discussions 已在 2026-12-10 开启。
- [ ] **弹窗位置可配置**（2026-12-10 提出）
  现状：`PopupWindowController.computeFrame` 写死在目标屏幕可见区域的水平居中、距底部 48pt。屏幕只能选「当前活跃 / 主屏 / 鼠标所在」，位置不能选。
  想要的效果：设置页可以选弹出位置，并支持相对某个参照物定位。待定的几个点：
  - 锚点：屏幕九宫格（上/中/下 × 左/中/右），外加「菜单栏图标下方」「鼠标附近」。
  - 偏移：距屏幕边缘的边距，默认保持现在的 48pt。
  - 动画方向要跟着变：现在是从下往上滑入、往下滑出，放到顶部时要反过来。
  - 要避开刘海屏和 Dock，沿用 `visibleFrame`。
  - 设置存 `UserDefaults`，和 `PopupScreenMode` 放在一起；先做九宫格，其余看反馈。
- [ ] **依赖与安全自动化**：Dependabot（Cargo + GitHub Actions）、`cargo-deny`（许可证和已知漏洞）。

## P2：v0.3+，长期投入

- [ ] **声明式驱动补完**：`driver/declarative.rs` 目前只有 99 行占位，只会按厂商前缀匹配。要补电量解析、开合盖、控制指令，以及本地 manifest 加载，目标是社区只写 JSON 就能适配新机型。
- [ ] **Apple 签名与公证**（搁置，见 D1）：替换现在的 ad-hoc 签名加 `xattr -cr` 方案。决策变更后再启动。
- [ ] **四个品牌驱动**：华为、三星、索尼、Bose。目前只有 `docs/protocols.md` 里的调研，没有协议实现和回放 fixture。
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
- 2026-12-17：完成 P2「界面多语言（macOS App 一期）」，新增 `en.lproj` / `zh-Hans.lproj` 双语资源、应用内实时语言切换、内置扬声器 CoreAudio 无语言依赖识别、结构化 FFI 错误映射与 `check-i18n.py` CI 门禁。
- 2026-12-17：完成 P2「界面多语言（单文件采集 CLI 二期）」，`scripts/lidpop-capture.swift` 支持自动语言识别与 `--lang en|zh` 参数切换，`check-i18n.py` 与 CI 同步覆盖双语校验。
