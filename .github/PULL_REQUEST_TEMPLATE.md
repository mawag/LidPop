## 改了什么

<!-- 一两句话说清楚改动和原因，关联的 Issue 写在这里，例如 Closes #12 -->

## 在什么环境测过

<!-- 涉及设备行为的改动，请写明耳机型号和 macOS 版本；纯文档、CI 可以不填 -->

## 提交前自查

- [ ] `cargo fmt --all --check` 和 `cargo clippy --workspace --all-targets -- -D warnings` 通过
- [ ] `cargo test --workspace` 通过
- [ ] 改了 macOS 壳的话，`./scripts/build-macos.sh --debug` 能构建，且 `python3 scripts/check-i18n.py` 通过
- [ ] 没有提交真实蓝牙 MAC、本机地址尾号或个人设备名（见 [脱敏要求](../CONTRIBUTING.md#隐私与脱敏底线)）
- [ ] 新增或修改了行为的话，补了测试或回放样本
