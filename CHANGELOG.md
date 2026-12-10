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

### 变更
- 设置页的「保存并热更新」改叫「保存」，保存成功后自动关闭窗口；保存失败（比如本机蓝牙地址格式不对）时窗口保留，底部红字说明原因。
- CI 增加 `cargo fmt --check`，clippy 改为 `-D warnings`；Rust 工具链固定在 1.96.0（`rust-toolchain.toml`），本地、CI、Release 共用。
- 清掉 5 类 clippy 告警，全仓库统一 `cargo fmt`。

### 修复
- 近场弹窗圆角外会露出一圈方形的毛玻璃底色（顶部和左下角最明显）。毛玻璃底板改用 `maskImage` 裁圆角，并和卡片统一成同一种圆弧。

## [0.1.0] - 尚未打标签

早期预览版，`Cargo.toml` 里已是这个版本号，但还没有发布 Release。

- 开盖近场弹窗：被动监听 BLE 广播，信号强度窗口加冷却锁定触发，带 3D 掀盖动效，投屏时自动防打扰。
- 实时电量展示与菜单栏控制。
- 连接耳机时只切系统默认输出，不动麦克风。
- 跨品牌降噪控制，按设备真实能力渲染选项。
- 支持 Apple / Beats 与小米 / Redmi 两类耳机。
