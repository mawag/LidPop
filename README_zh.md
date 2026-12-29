# LidPop

[English](README.md) | **简体中文**

[![CI][ci-badge]][ci-url]
[![Release][release-badge]][release-url]
![macOS][macos-badge]
![Rust][rust-badge]
![Swift][swift-badge]
[![License][license-badge]][license-url]

[ci-badge]: https://img.shields.io/github/actions/workflow/status/mawag/LidPop/ci.yml?branch=main&label=CI&logo=githubactions&logoColor=white
[ci-url]: https://github.com/mawag/LidPop/actions/workflows/ci.yml
[release-badge]: https://img.shields.io/github/v/release/mawag/LidPop?include_prereleases&label=Release&logo=github
[release-url]: https://github.com/mawag/LidPop/releases
[macos-badge]: https://img.shields.io/badge/macOS-13%2B%20%28Universal%29-000000?logo=apple&logoColor=white
[rust-badge]: https://img.shields.io/badge/Rust-Core-DEA584?logo=rust&logoColor=white
[swift-badge]: https://img.shields.io/badge/Swift-5.9%2B-F05138?logo=swift&logoColor=white
[license-badge]: https://img.shields.io/github/license/mawag/LidPop?label=License
[license-url]: LICENSE


一个跑在 macOS 菜单栏上的开源蓝牙耳机助手：开盖近场弹窗、电量展示、一键连接并切换音频输出，还能在一个界面里直接控制降噪模式——不管是 Apple / Beats 还是小米 / Redmi 耳机都能用。

> 项目处于早期预览阶段（`v0.1.0`），底层采用 **Rust 核心引擎 + UniFFI + 原生 SwiftUI / AppKit** 架构，目前优先打磨 macOS 体验，后续计划逐步支持更多耳机品牌与桌面平台。

<p align="center"><img src="docs/assets/popup-demo.gif" alt="LidPop 近场弹窗：耳机 3D 展开，同时显示实时电量与降噪模式" width="340"></p>

## 它能做什么

- **开盖近场弹窗与 3D 动效**：被动监听 BLE 广播，靠信号强度窗口与冷却锁定机制触发；28pt 原生毛玻璃浮动面板不抢占全屏 IDE 或视频焦点，入耳式是四段阻尼弹簧的掀盖加双耳升起，头戴式展开后停在陈列角度；切换降噪模式时主视觉会有一圈声学脉冲，右上角可以重播开盖动画，鼠标移入会暂停自动收起；投屏或全屏演示时自动防打扰，陌生设备一键忽略。
- **实时电量与菜单栏控制**：支持头戴式横向电量卡与 TWS 左/右/充电盒三段环形微仪表；菜单栏支持外露当前连接耳机最低电量，点开自动刷新并置顶展开活跃设备，底部单行日志可滑出完整日志抽屉；已配对列表自动过滤非耳机蓝牙设备，已连接耳机借助系统外设电源事件自动更新电量；蓝牙关着或没给权限时，面板会直接提示，并能一键跳到系统设置里对应的页面。
- **连接并只切输出，不动麦克风**：连上耳机时只切换系统默认音频输出，绝不把输入切到耳机导致音质掉成 HFP 电话音；弹窗和菜单栏主按钮在生效后会直接切换为「已是默认输出（点击切回扬声器）」。
- **跨品牌降噪控制**：按设备真实能力动态渲染滑动分段胶囊与三态声学波纹（降噪内聚 / 通透外扩），不写死品牌分支；刚连上耳机时会自动静默同步当前降噪状态。
- **可视化近场校准与偏好设置**：单页双栏校准界面，实时信号条叠加快弹/普通阈值双参考线，支持暂停读数、管理改名绑定与忽略名单，并提供独立的菜单栏样式、动效、界面语言与开机自启开关。
- **本地弹窗皮肤**：内置造型是纯代码矢量画的。把透明 PNG / WebP / HEIC 图放进 `~/Library/Application Support/LidPop/Skins/<皮肤名>/`，在「设备管理」里点刷新就能换掉弹窗主视觉，不用重启；皮肤里没覆盖到的机型自动回退矢量，规范见 [皮肤说明](docs/skins.md)。广播里读不到颜色时，也可以给单台设备手动指定造型。
- **电池采集与分析（V1，纯本地）**：只记录你已配对的耳机，数据按月保存在本机（绝不上传），顺着现有系统事件顺手采集，不额外轮询唤醒耳机。独立分析窗口基于原生 `Swift Charts` 展示电量曲线、分工况实测满电续航、TWS 左右耳均衡度和相对自己早期基线的留存趋势，支持排除异常会话、重置基线和导出 CSV / JSON；不硬编“健康度百分比”。
- **中英双语**：界面默认跟随系统语言，也能在设置里随时切换简体中文 / English，不用重启。

## 当前支持情况

| 品牌 / 机型 | 近场弹窗与电量 | 连接 / 切输出 | 降噪控制（关闭/降噪/通透） | 说明 |
| :--- | :---: | :---: | :---: | :--- |
| **Beats Studio Pro** | ✅ | ✅ | ✅ | 通过 CoreAudio `'lstm'` 原生控制，已真机验证 |
| **Redmi Buds 5 Pro** | ✅ | ✅ | ✅ | 通过 RFCOMM RCSP + 双向鉴权，已真机验证 |
| **AirPods 系列** | ✅（AirPods 2 已真机验证） | ✅ | 🚧 Pro / 4 降噪待真机校验 | 支持开盖弹窗、连接弹窗、1% 原生电量与自动精确绑定；Pro 系列降噪控制欢迎提交真机反馈 |
| **Bose** | 📋 规划中（已完成协议调研） | — | — | BMAP 协议、免鉴权操作与适配路线已调研完毕，详见 [Bose 协议调研](docs/bose-protocol-research.md) |
| **华为 / 三星 / 索尼** | 📋 规划中 | — | — | 已完成协议调研与统一模型预留，详见 [协议参考](docs/protocols.md) |

完整的兼容矩阵、待校验机型和当前最急需的真机抓包样本见 [DEVICES.md](DEVICES.md)。

### 和同类工具的简单对比

| 特性 | LidPop | AirBuddy 3 | ToothFairy |
| :--- | :---: | :---: | :---: |
| 授权 / 价格 | 开源免费（MIT） | 付费 | 付费 |
| 同时覆盖 Apple / Beats 与小米 / Redmi | ✅ | 仅 Apple / Beats | 通用蓝牙 |
| 只切音频输出，绝不动麦克风 | ✅ | — | — |
| 跨品牌降噪模式控制 | ✅ | 仅 Apple / Beats | — |
| 纯本地续航与双耳均衡分析 | ✅ | 提醒 / 小组件 | 电量显示 |

## 下载安装（macOS 13+）

1. 到 [Releases](https://github.com/mawag/LidPop/releases) 下载最新的 `LidPop-macos-universal.dmg`（可一并下载 `.sha256` 校验文件）。通用包同时包含 `arm64` 和 `x86_64`：**Apple 芯片（`arm64`）已实机验证，Intel（`x86_64`）已通过 CI 编译链接校验但尚未在真机实跑，欢迎 Intel Mac 用户反馈。**
2. 双击打开 DMG，把 LidPop 拖进「应用程序」文件夹。
3. 可选校验完整性：`shasum -a 256 -c LidPop-macos-universal.dmg.sha256`
4. 第一次打开前在终端执行一次 `xattr -cr /Applications/LidPop.app`。App 目前采用 ad-hoc 签名、没做公证，不执行这一步 macOS 会提示“已损坏”，原因见下方「首次运行提示」。
5. 从「应用程序」里启动 LidPop，按提示允许蓝牙权限。

## 从源码构建（macOS 13+）

### 环境要求
- macOS 13.0 或更高版本
- Rust 工具链（`rustup` / `cargo`），具体版本固定在 `rust-toolchain.toml` 里，`rustup` 会自动安装
- Swift 5.9+（Xcode 或 Xcode Command Line Tools 自带即可）

### 构建并运行

```bash
git clone https://github.com/mawag/LidPop.git
cd LidPop

# 跑一遍 Rust 核心单测
cargo test --workspace

# 编译 Rust FFI、生成 Swift 绑定并打包 target/LidPop.app
./scripts/build-macos.sh
open target/LidPop.app
```

开发调试时也可以加上 `--debug` 加快编译：

```bash
./scripts/build-macos.sh --debug
```

默认只编本机架构。想在本地打出和 Release 一样的通用版 DMG / Zip / SHA256（同时包含 arm64 和 x86_64），一条命令就能搞定：

```bash
# 编通用版并打 DMG（产物在 target/LidPop-macos-universal.dmg；不加 --universal 时按本机架构命名）
./scripts/build-macos.sh --universal --dmg

# 一键出齐 Release 全部产物（通用二进制 .app + DMG + Zip + SHA256）
./scripts/build-macos.sh --release
```

### 首次运行提示（Gatekeeper 与蓝牙权限）

1. **未公证提示**：本地脚本或 Release 产物目前使用 ad-hoc 签名。从网上下载的 DMG 会被 macOS 打上隔离标记，拖出来的 App 也会带着，所以换成 DMG 安装也还是要处理这一步。首次打开如果遇到 macOS 提示“已损坏”或“无法验证开发者”，在终端执行一次即可放行：
   ```bash
   xattr -cr /Applications/LidPop.app   # 或你实际放置的 LidPop.app 路径
   ```
2. **蓝牙权限**：首次启动会弹出蓝牙授权请求，请点「允许」；如果错过弹窗，可在「系统设置 → 隐私与安全性 → 蓝牙」里勾选 `LidPop`，菜单栏面板里的「打开系统设置」按钮会直接跳过去。如果启动后才去补开权限，回到菜单栏面板会看到「蓝牙权限已开启，重启后生效」的提示，直接点「立即重启」即可。
3. **运行日志**：排查问题时可直接点菜单栏底部的「查看日志」（抽屉里可切换 error / info / debug 级别，右上角支持外部打开），或查看 `~/Library/Logs/LidPop/lidpop.log`。

## CLI 抓包与新耳机单文件采集工具

想帮 LidPop 适配你手头的新耳机？无需下载源码，直接到 [Releases](https://github.com/mawag/LidPop/releases) 下载单文件工具 `lidpop-capture-macos-universal` 运行即可（或在仓库根目录跑 `./scripts/capture-device.sh`），它会引导填写电量、录制蓝牙协议、自动脱敏并打包成 `.zip`：

```bash
# 本地编译独立的通用版单文件采集工具（无需编整个 App）
./scripts/build-macos.sh --universal --capture

# 或直接运行向导
./scripts/capture-device.sh
```

如果需要手动扫描或离线回放，也可以直接使用 `lidpop-cli`：

```bash
# 扫描并打印附近 Apple / Xiaomi 耳机广播
cargo run -p lidpop-cli -- scan --vendor all --duration 20

# 录制样本并检查跳变字节
cargo run -p lidpop-cli -- scan --vendor apple --duration 40 --record /tmp/sample.jsonl
cargo run -p lidpop-cli -- inspect /tmp/sample.jsonl
```

## 文档与参与贡献

- [支持设备清单](DEVICES.md) — 完整兼容矩阵与最急需的真机抓包样本
- [架构设计](docs/architecture.md) — 分层设计、目录结构与近场防抖状态机
- [协议参考](docs/protocols.md) — 多品牌蓝牙耳机通信方式对比与实测笔记
- [Bose 协议调研](docs/bose-protocol-research.md) — BMAP 协议拆解、免鉴权控制点与适配路线
- [弹窗皮肤规范](docs/skins.md) — 本地皮肤目录结构、命名规范与矢量回退规则
- [适配新耳机](docs/add-a-device.md) — 如何用 CLI 录制并脱敏你手头耳机的广播样本
- [贡献指南](CONTRIBUTING.md) — 本地测试、脱敏规范与 PR 说明
- [路线图](docs/roadmap.md) — 接下来要做什么、已经定了哪些取舍
- [安全策略](SECURITY.md) 与 [行为准则](CODE_OF_CONDUCT.md)

欢迎提 Issue 或 PR 一起把更多机型接进来！

## 声明与致谢

- 本项目为个人独立维护的开源项目，与 Apple、Beats、Xiaomi、Redmi 等任何硬件厂商均无关联，也不是官方客户端。
- 协议整理过程中参考了 `librepods`、`capod`、`BeatsBar`、`BudsLink`、`MiBudsClient`、`Gadgetbridge`、`OpenFreebuds`、`GalaxyBudsClient`、`SonyHeadphonesClient`、`based-connect` 等开源社区项目的公开资料。
- 采用 [MIT License](LICENSE) 开源。
