# 贡献指南

欢迎给 LidPop 提 Issue、补丁或新机型适配！

## 本地开发检查

提交代码前，建议在仓库根目录跑一遍下面两步：

```bash
cargo test --workspace
./scripts/build-macos.sh --debug
```

如果只改了 Rust 核心逻辑，也顺手跑一下格式和静态检查：

```bash
cargo fmt --all --check
cargo clippy --workspace --all-targets -- -D warnings
```

改了 macOS 界面文案或单文件采集工具 `lidpop-capture.swift` 时，记得同步补齐 `en.lproj` / `zh-Hans.lproj` 的双语字符串，并跑一下一致性检查：

```bash
python3 scripts/check-i18n.py
```

上面这几条和 CI 完全一致，本地过了，CI 就不会因为格式、告警或双语遗漏红灯。

## 隐私与脱敏底线

因为项目涉及蓝牙抓包和设备地址，提交 PR 或 Issue 时请务必注意：
- **不要提交**包含真实蓝牙 MAC、本机地址尾号或个人设备名称的原始 `.jsonl` 抓包；
- 测试用例里的示例地址请统一使用本地管理段假地址（例如 `02:00:00:xx:xx:xx`）；
- 若要贡献新耳机适配，请先按 [适配新耳机](docs/add-a-device.md) 过滤并脱敏样本。

## 提交与分支

- 默认主分支为 `main`，小步改动直接提 PR 到 `main` 即可；
- 提交信息写清楚改了什么、在哪款设备/系统版本上测过，能附上 `lidpop-cli` 回放单测更好。
