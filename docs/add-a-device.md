# 如何帮 LidPop 适配你的耳机

蓝牙耳机型号太多，单靠作者手边的几副设备很难测全。如果你手头有 AirPods、华为、三星、索尼、Bose 或其他型号的小米/Redmi 耳机，可以按下面的步骤录一段脱敏样本发给我们。

## 1. 编译探测工具

在仓库根目录编译 CLI 工具：

```bash
cargo build -p lidpop-cli
```

首次在终端里运行如果弹出系统蓝牙授权提示，请点「允许」（或在「系统设置 → 隐私与安全性 → 蓝牙」里授权给你正在用的终端）。

## 2. 录制 BLE 广播样本

挑一个周围干扰少一点的时间，准备 40 秒左右的录制，期间按顺序做这几个动作并记下大概时间点：
1. 先把耳机放回盒内合盖（或关机）；
2. 开始命令后，开盖（或开机）；
3. 取出单耳 / 佩戴 / 放回；
4. 合盖或关机，再多录 10 秒看广播何时停止。

按品牌过滤录制（如果没抓到包，把 `--vendor` 改成 `all`）：

```bash
# Apple / Beats 系
./target/debug/lidpop-cli scan --vendor apple --duration 40 --record /tmp/my-earbuds.jsonl

# Xiaomi / Redmi 系
./target/debug/lidpop-cli scan --vendor xiaomi --duration 40 --record /tmp/my-earbuds.jsonl
```

录完后可以用 `inspect` 看一眼哪些字节在跟着开合盖/充电跳变：

```bash
./target/debug/lidpop-cli inspect /tmp/my-earbuds.jsonl
```

## 3. 探测经典蓝牙服务（可选，用于降噪控制）

先把耳机连上这台 Mac，然后用包装好的探测 App 读取 SDP 服务列表：

```bash
./scripts/run-probe-app.sh --rebuild
./scripts/run-probe-app.sh list
```

> 为什么不能直接跑裸 `swift`？macOS 后台蓝牙守护进程要求进程以带 `Info.plist` 的 `.app` bundle 身份启动，才能正常收到通道回调。

如果只需要查某个设备并刷新 SDP：

```bash
./scripts/run-probe-app.sh list --sdp-refresh "你的耳机关键词"
```

## 4. 上传前的脱敏检查（重要）

**不要直接把原始 `.jsonl` 或完整 `list` 输出原样贴到 GitHub Issue**，因为里面可能混进了周围邻居的耳机、你的手机或手表地址：

1. 在 `.jsonl` 里只保留你自己那副耳机的记录（可以用 `local_name` 或已知 Manufacturer/Service UUID 过滤）；
2. 把文件里出现的真实蓝牙 MAC、本机 MAC 尾号、个人设备名（比如“某某的 AirPods”）替换掉；
3. 提交 `Device Support` Issue 时，顺便附上录制时的**左/右/盒真实电量百分比**，方便快速对齐字节位。
