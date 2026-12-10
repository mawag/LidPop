# LidPop 路线图与待办跟进

> 现状基线：`v0.1.0` 早期预览版，约 1.13 万行（Rust 6.1k + Swift 5.2k），57 个单元测试通过。
> 基线核对日期：2026-12-10。做完一项就把 `[ ]` 改成 `[x]`，顺手写上日期或 PR 号。

整体思路只有一句话：先把已有东西收拾体面（P0），再让普通用户装得上、社区贡献得动（P1），最后才去啃协议和签名这些硬骨头（P2）。

## P0：低成本、立刻见效

- [x] **修掉 5 类 Clippy 告警**（2026-12-10，`-D warnings` 下零告警）
  涉及 `engine.rs`、`config.rs`、`driver/aap.rs`、`driver/*_mma.rs`。
  现状：`filter_map` 遇 Err 会死循环、Default 后字段赋值、循环变量只用于索引、可折叠的 `if`、手写字符比较。
- [x] **跑一遍 `cargo fmt`，单独一个 commit**（2026-12-10，涉及 16 个文件）
  现状 `cargo fmt --check` 有 139 处差异。格式化的 diff 会很大，一定要和功能改动分开提交，不然后面没法 review、也不好 blame。
- [x] **CI 把门禁锁死**（2026-12-10，待推送后观察 GitHub 上的实际运行结果）
  `.github/workflows/ci.yml` 加 `cargo fmt --check` 和 `cargo clippy ... -- -D warnings`。必须排在前两项之后，否则 CI 当场变红。
- [ ] **App 图标**：补 `.icns`，`Info.plist` 加 `CFBundleIconFile`（现在 `Resources/` 下只有 Info.plist）。
- [ ] **开机自启**：接 `SMAppService` 登录项（Swift 源码里目前没有任何引用）。
- [ ] **README 加演示**：3D 掀盖弹窗、菜单栏面板各录一段 GIF 或短视频（README 现在一张图都没有）。
- [ ] **英文 README**：英文做主 `README.md`，中文挪到 `README_zh.md`。
- [ ] **补社区文件**：`CHANGELOG.md`、`SECURITY.md`、`CODE_OF_CONDUCT.md`、`.github/PULL_REQUEST_TEMPLATE.md`、`.github/ISSUE_TEMPLATE/config.yml`（把咨询类问题导到 Discussions）。

## P1：v0.2 里程碑，打通普通用户和社区贡献

- [ ] **`lidpop-cli sanitize` 子命令**
  按设备过滤，自动哈希替换 MAC、设备名等敏感字段，取代 `docs/add-a-device.md` 里的手动脱敏步骤。做完后同步改这份文档。
- [ ] **导出诊断包**：菜单栏加“导出诊断信息”，打包脱敏日志、系统版本、蓝牙设备能力快照。
- [ ] **Release 出 Universal Binary**（arm64 + x86_64）。现在 `release.yml` 只产出 `LidPop-macos-arm64.zip`，Intel 用户用不了。
- [ ] **DMG 安装包 + Homebrew Cask**（`brew install --cask lidpop`）。
- [ ] **检查更新**：先做轻量版，调 GitHub Release API 比对版本号；Sparkle 等签名问题解决后再考虑。
- [ ] **AirPods 系列实机校验**
  `apple.rs` 头部仍标注“偏移与位定义来自社区资料、未实机验证”。要验证左右耳翻转 `flipped`、自适应模式和降噪切换，并补 AirPods 4、AirPods Max (USB-C)、Beats Solo 4 等新型号 ID。每个结论都要有脱敏回放样本。
- [ ] **设备兼容清单**：拆出 `DEVICES.md`（或结构化 JSON），标固件版本和各功能实测状态，别让 README 表格膨胀。
- [ ] **开 GitHub Discussions，公开 Roadmap**：本文件整理后可直接作为公开版本，并给合适的任务打 `good first issue`。
- [ ] **依赖与安全自动化**：Dependabot（Cargo + GitHub Actions）、`cargo-deny`（许可证和已知漏洞）。

## P2：v0.3+，长期投入

- [ ] **声明式驱动补完**：`driver/declarative.rs` 目前只有 99 行占位，只会按厂商前缀匹配。要补电量解析、开合盖、控制指令，以及本地 manifest 加载，目标是社区只写 JSON 就能适配新机型。
- [ ] **Apple 签名与公证**：替换现在的 ad-hoc 签名加 `xattr -cr` 方案。
- [ ] **四个品牌驱动**：华为、三星、索尼、Bose。目前只有 `docs/protocols.md` 里的调研，没有协议实现和回放 fixture。
- [ ] **Swift 侧自动化测试**：`Package.swift` 里还没有 `testTarget`。
- [ ] **界面多语言**：SwiftUI 用 String Catalog（`.xcstrings`）做中英双语，目前工程里零本地化字符串。
- [ ] **跨平台壳**：Linux / Windows。`lidpop-core` 已经解耦，但目前只有 `platforms/macos`，`driver/aap.rs` 的 L2CAP 路径也没在真机上跑过。

## 需要先拍板的事项

这几项不是写代码能解决的，会卡住后续进度：

1. **Apple Developer 账号**：签名、公证、Sparkle 都依赖它，要付年费。决定做不做、什么时候做，会影响 P1 里“检查更新”走哪条路。
2. **AirPods 真机**：校验需要有设备，并且能边开合盖边抓包。没有设备的话，这项只能靠社区贡献样本。
3. **英文化的节奏**：README 先行还是界面一起做。建议 README 先行，界面放 P2。

## 变更记录

- 2026-12-10：初版，基于 v0.1.0 现状整理。
