# 更新日志

格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，版本号遵循语义化版本。

## [未发布]

### 新增
- README 增加近场弹窗的演示 GIF。
- App 图标：Midnight 主题，源文件是 `platforms/macos/Resources/AppIcon.svg`，用 `scripts/generate-app-icon.sh` 生成 `.icns`，只依赖系统自带工具。
- 设置页底部新增「开机自启」开关，基于系统登录项（`SMAppService`），状态直接读系统，不另存偏好。ad-hoc 签名的应用可能需要在「系统设置 → 通用 → 登录项」里再点一次允许，开关旁会有提示。
- 英文 README（`README.md`），中文版移到 `README_zh.md`。
- 路线图文档 `docs/roadmap.md`。
- `SECURITY.md`、`CODE_OF_CONDUCT.md`、PR 模板，以及 Issue 入口配置（咨询走 Discussions，漏洞走私密上报）。
- 诊断日志：每 3 秒采样一次已配对设备的系统连接状态，只在变化时记 info；Beats 载荷里用于判断"已连本机"的标志位和尾号在 debug 级别输出；启动时记录本机蓝牙地址。用来收集数据，不影响行为。
- 日志级别：菜单栏「查看日志」抽屉里可以切换 error / info / debug，选完立即生效并记住，默认 error。Rust 引擎、BLE 扫描和运行时的日志（`log` crate）也通过 UniFFI 回调汇入同一个日志文件，标签带 `core.` 前缀，级别和 Swift 侧一起控制。error 只记异常；info 记弹窗触发/收起、判定离场、连接、切换输出/降噪、配置变更等关键事件；debug 额外记逐包的 RSSI 与防抖窗口、广播间隔、不弹窗的原因、状态补丁、蓝牙收发字节等。日志文件每行带级别，超过 20MB 自动换成 `lidpop.log.1` 备份。

### 变更
- 设置页的「保存并热更新」改叫「保存」，保存成功后自动关闭窗口；保存失败（比如本机蓝牙地址格式不对）时窗口保留，底部红字说明原因。
- CI 增加 `cargo fmt --check`，clippy 改为 `-D warnings`；Rust 工具链固定在 1.96.0（`rust-toolchain.toml`），本地、CI、Release 共用。
- 清掉 5 类 clippy 告警，全仓库统一 `cargo fmt`。

### 修复
- 戴着耳机正常使用时会重复弹窗：引擎把"7 秒没收到广播"当成设备离场，但真机上 Beats Studio Pro 戴着时广播最大间隔到过 10.2 秒（蓝牙规范的广播间隔上限是 10.24 秒），被误判离场后又当成新到场，于是重复弹窗。现在离场静默阈值不低于 15 秒（协议上限加一半余量），配置文件里旧的 7 秒也按 15 秒算。
- 近场弹窗圆角外会露出一圈方形的毛玻璃底色（顶部和左下角最明显）。毛玻璃底板改用 `maskImage` 裁圆角，并和卡片统一成同一种圆弧。

## [0.1.0] - 尚未打标签

早期预览版，`Cargo.toml` 里已是这个版本号，但还没有发布 Release。

- 开盖近场弹窗：被动监听 BLE 广播，信号强度窗口加冷却锁定触发，带 3D 掀盖动效，投屏时自动防打扰。
- 实时电量展示与菜单栏控制。
- 连接耳机时只切系统默认输出，不动麦克风。
- 跨品牌降噪控制，按设备真实能力渲染选项。
- 支持 Apple / Beats 与小米 / Redmi 两类耳机。
