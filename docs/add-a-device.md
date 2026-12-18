# 如何帮 LidPop 适配你的耳机

蓝牙耳机型号太多，单靠作者手边的几副设备很难测全。如果你手头有 AirPods、华为、三星、索尼、Bose 或其他型号的小米/Redmi 耳机，按下面任意一种方式录一份脱敏样本发给我们，就能帮大家一起把这款机型接进来。

## 方式一：下载单文件采集工具（推荐，无需源码和任何依赖）

不用克隆仓库，也不用装 Rust、Xcode 或 Python，直接到 [Releases](https://github.com/mawag/LidPop/releases) 下载单个可执行文件 `lidpop-capture-macos-universal`（Apple 芯片和 Intel 通用），在终端运行即可：

```bash
chmod +x ~/Downloads/lidpop-capture-macos-universal
xattr -cr ~/Downloads/lidpop-capture-macos-universal
~/Downloads/lidpop-capture-macos-universal
```

如果你已经在本地克隆了仓库，也可以直接跑便捷入口（会自动编译并启动这个单二进制）：

```bash
./scripts/capture-device.sh
```

工具自带中英双语界面，默认按系统语言自动切换；想手动指定语言的话，加上 `--lang en` 或 `--lang zh` 即可。

工具会一步步带你完成全部采集，大约 2~3 分钟：
1. **填写耳机基本信息**：品牌、型号、形态（真无线 TWS 或头戴式）、固件版本等；
2. **记录真实电量与状态**：左/右耳/充电盒当前百分比、充电状态、当前降噪模式（方便后续精准对齐协议里的字节位）；
3. **自动探测经典蓝牙与系统信息**：从列表里按编号选出你的耳机，自动采集 SDP 服务、RFCOMM 通道、IORegistry 电量（Apple/Beats 还会顺带只读探测原生 CoreAudio 端点）；
4. **分动作引导录制 BLE 广播**：内置 CoreBluetooth 扫描，按提示做「合盖 → 开盖 → 取左耳 → 取双耳 → 放回合盖」几个小动作，自动记录精确时间轴并生成跳变分析；
5. **自动隐私脱敏并打包**：自动把你的真实蓝牙 MAC、本机蓝牙尾号、个人设备名称替换成假数据，过滤掉其他已配对设备与邻居名称，最后打包成一个 `.zip` 放到桌面（`~/Desktop/lidpop-capture-*.zip`）。

完成后按终端提示把 `.zip` 拖进 GitHub 的 `Device Support` Issue（或直接发给维护者），并贴上包里自动生成的 `report.md` 内容即可。

---

## 方式二：手动分步采集（进阶 / 调试用）

如果你想自己控制每个命令的参数，也可以手动分步执行：

### 1. 编译探测工具

```bash
cargo build -p lidpop-cli
```

首次在终端里运行如果弹出系统蓝牙授权提示，请点「允许」（或在「系统设置 → 隐私与安全性 → 蓝牙」里授权给你正在用的终端）。

### 2. 录制 BLE 广播样本

挑一个周围干扰少一点的时间，把耳机放在 Mac 旁边，准备 40 秒左右的录制，期间按顺序做这几个动作并记下大概时间点：
1. 先把耳机放回盒内合盖（或关机）；
2. 开始命令后，开盖（或开机）；
3. 取出单耳 / 佩戴 / 放回；
4. 合盖或关机，再多录 10 秒看广播何时停止。

按品牌过滤录制（不确定就用 `--vendor all`）：

```bash
# Apple / Beats 系
./target/debug/lidpop-cli scan --vendor apple --min-rssi -78 --duration 40 --record /tmp/my-earbuds.jsonl

# Xiaomi / Redmi 系
./target/debug/lidpop-cli scan --vendor xiaomi --min-rssi -78 --duration 40 --record /tmp/my-earbuds.jsonl
```

录完后可以用 `inspect` 看一眼哪些字节在跟着开合盖/充电跳变：

```bash
./target/debug/lidpop-cli inspect /tmp/my-earbuds.jsonl
```

### 3. 探测经典蓝牙服务（可选，用于降噪控制）

先把耳机连上这台 Mac，然后用包装好的探测 App 读取 SDP 服务列表：

```bash
./scripts/run-probe-app.sh --rebuild
./scripts/run-probe-app.sh list --sdp-refresh "你的耳机关键词" --device "你的耳机关键词"
```

> 为什么不能直接跑裸 `swift`？macOS 后台蓝牙守护进程要求进程以带 `Info.plist` 的 `.app` bundle 身份启动，才能正常收到通道回调。

### 4. 手动上传前的脱敏检查（重要）

**不要直接把原始 `.jsonl` 或完整 `list` 输出原样贴到 GitHub Issue**，因为里面可能混进了周围邻居的耳机、你的手机或手表地址：

1. 在 `.jsonl` 里只保留你自己那副耳机的记录（可以用 `local_name` 或已知 Manufacturer/Service UUID 过滤）；
2. 把文件里出现的真实蓝牙 MAC、本机 MAC 尾号、个人设备名（比如“某某的 AirPods”）替换掉；
3. 提交 `Device Support` Issue 时，顺便附上录制时的**左/右/盒真实电量百分比**，方便快速对齐字节位。
