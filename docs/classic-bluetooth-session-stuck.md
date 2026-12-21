# 休眠后「我的设备」清空、只剩附近广播：排查与修复记录

记录日期：2026-12-21，基线提交：`7a120cd`，复现环境：macOS 27.3 长驻运行。

## 现象

LidPop 连续挂了两三天后，点开菜单栏面板出现了一个挺诡异的状态：

- 顶栏状态点还是绿的，文字显示「扫描中」；
- 「附近广播」页签正常在收包（列表里有 9 台附近设备）；
- 「我的设备」页签却变成 `0`，提示「系统暂无已配对蓝牙耳机」，点「刷新」也没反应；
- 去终端跑 `system_profiler SPBluetoothDataType`，或者另外新起一个小进程调 `IOBluetoothDevice.pairedDevices()`，系统里那 6 台已配对设备（4 副耳机 + 1 台手机 + 1 块手表）其实全都在，一台都没丢。

## 排查过程与根因

翻了一下 `~/Library/Logs/LidPop/lidpop.log` 和 `lidpop.log.1`，再对照 macOS 统一日志（`/usr/bin/log show`），时间线一下就对上了，不是配置丢了，也不是非耳机过滤误杀。

1. **昨晚 22:24:11，系统 `bluetoothd` 自己退出了**
   DarkWake 期间 `bluetoothd` 触发了超时自重启，系统日志里留着这么一行：

   ```text
   bluetoothd BT_MAC_DARK_WAKE_TAKE_TOO_LONG -- exit(0) -- restart bluetoothd
   ```

   进程内的 4 条蓝牙 XPC 连接（3 条 BLE Central 会话 + 1 条 `IOBluetooth` 底层用来查经典蓝牙设备的 `CBClassicManager` 会话）跟着全部断开重连，日志里紧接着刷了 `XPC connection interrupted, resetting`。

2. **22:41:27 DarkWake 重连时撞上 `tccd` 瞬断，经典蓝牙会话被锁死**
   刚唤醒那一瞬间用户态 `tccd` 还没起来（日志里有 `user tccd unavailable`），4 条会话向新 `bluetoothd` 重新 check-in 时都吃了闭门羹：
   - 3 条 BLE Central 会话先收到 `state updated: Unauthorized`；
   - 唯独 `IOBluetoothCoreBluetoothCoordinator.sharedInstance.classicManager` 对应的那条经典蓝牙会话（`io.github.mawag.lidpop-classic-<pid>-27`），拿到 `TCC approval status: 1` 后直接被 `bluetoothd` 打上了 `state = "Unsupported"`。

3. **2 秒后两边分道扬镳**
   22:41:29 蓝牙恢复就绪时，`bluetoothd` 给那 3 条 BLE 会话都推了 `state updated: On`，BLE 扫描正常复活；可它对那条已经标成 `"Unsupported"` 的经典蓝牙会话再没发过恢复消息，就这么一直晾在 `"Unsupported"`。

4. **为什么「附近广播 9」，「我的设备」却是 `0`？**
   - `BluetoothAvailabilityMonitor` 当时只盯着 `CBCentralManager`，看到它是 `.poweredOn` 就以为一切正常，顶栏继续亮绿灯；
   - `IOBluetoothDevice.pairedDevices()` 底层会分别查经典蓝牙和 BLE 两份已配对列表：
     - 查经典蓝牙（`CBMsgIdRetrievePairedPeersWithOptions`）时，`bluetoothd` 直接报错丢弃：`Ignoring XPC message as state is "Unsupported"`，返回 0 台，所以 4 副耳机全没了；
     - 查 BLE 已配对（`CBMsgIdPairingAgentRetrievePairedDevices`）倒是正常的，返回了手机和手表 2 台；
     - 再经过 `ClassicBluetoothBridge.isHeadphoneDevice` 把手机和手表滤掉，日志里就变成了 `已配对蓝牙设备 2 台，过滤后耳机 0 台`。

顺手还做了一组实验：在进程内模拟 `classicManager` 进到 `state = 2`（`Unsupported`）之后，公开的 `IOBluetoothHostController.default()?.powerState` 依然骗你说蓝牙是开着的（`1`）；直接对 `CBXpcConnection` 做 `disconnect()` 再 `connect()` 也救不回来，`pairedDevices()` 还是只有 2 台。也就是说，会话状态锁在 `bluetoothd` 服务端，进程内靠重连 XPC 没法解开，只有拉起新进程建新会话才能恢复。

## 怎么修的

既然进程内救不回来，方案上就别硬去替换私有框架里的对象了（既脆弱又容易在后续 macOS 大版本崩），直接复用现有的 3 秒连接采样和 LaunchServices 重启通道，做成「只读探测 + 后台静默自重启 + 降级提示」。

### 1. 只读探测经典蓝牙会话状态（`HalBridge`）

- **`ClassicBluetoothBridge.swift`**：新增 `ClassicBluetoothSessionState`（原始值与 `CBManagerState` 一致）和 `classicSessionState()`。全程走 `NSClassFromString` + `responds(to:)` + `method(for:)` + `unsafeBitCast` 调 ObjC IMP，不碰 KVC 的 `value(forKey:)`，哪天系统改了私有类名或 selector，直接安全返回 `nil`，不会抛异常崩溃。
- **`BluetoothConnectionWatcher.swift`**：在现有 3 秒采样（默认间隔没动）里顺带调一次 `classicSessionState()`。只有连续 2 次看到 `.unsupported` 才认为真卡死了（排除瞬态抖动），在刚好达到阈值时记一条 error 日志避免每 3 秒刷屏，并持续回调上层 `onClassicSessionUnsupported`，直到上层完成重启或进入降级态。

### 2. 静默自重启与防误伤边界（`LidPopApp`）

`AppState.handleClassicSessionUnsupported()` 加上了几道保险：

- **BLE 必须正常**：只认 `bluetoothAvailability == .ready` 的分裂状态，蓝牙本身关着或未授权时绝不乱重启；
- **前台操作延后**：设置窗口正开着（`settingsController.isVisible`）或正在执行连接 / 切降噪时先跳过，等下个采样周期再试，别把用户正在改的参数或操作打断；
- **磁盘 `.app` 存在校验**：`canAutoRelaunchApp` 除了看后缀是 `.app`，还检查文件是否真在磁盘上。有些开发场景是旧工作区编好运行后把目录删了（这次排查刚好撞上），这种情况下自动重启拉不起来，得直接降级提示；
- **10 分钟跨进程冷却**：写 `UserDefaults` 的 `lidpop.lastClassicAutoRelaunchAt`（600 秒），防止极端系统环境下新进程起来还是 `.unsupported` 导致无限重启循环。冷却期内或者拉起新实例失败时，不再退出当前进程，切到新增的 `BluetoothAvailability.classicSessionResetRequired` 态，在菜单栏弹黄卡说明情况（`.app` 可重启时带「立即重启」按钮）；
- **恢复自清**：如果后续 `refreshPaired()` 正常读到了已配对设备，自动把降级态切回 `.ready`；蓝牙状态从非 `.ready` 切回 `.ready` 时也顺手补一次 `refreshPaired()`。

涉及的改动文件：

- `platforms/macos/Sources/HalBridge/ClassicBluetoothBridge.swift`
- `platforms/macos/Sources/HalBridge/BluetoothConnectionWatcher.swift`
- `platforms/macos/Sources/LidPopApp/BluetoothAvailabilityMonitor.swift`
- `platforms/macos/Sources/LidPopApp/AppState.swift`
- `platforms/macos/Sources/LidPopApp/MenuBarPopoverView.swift`
- `platforms/macos/Sources/LidPopApp/Settings/SettingsView.swift`
- `platforms/macos/Resources/{en,zh-Hans}.lproj/Localizable.strings`

## 验证记录

- `python3 scripts/check-i18n.py`：通过（`Localizable.strings=226 keys`，`InfoPlist.strings=1 keys`，`en` / `zh-Hans` 完整无漏翻、无代码残留中文）。
- `./scripts/build-macos.sh --debug`：通过，Rust `lidpop-ffi`、UniFFI Swift 绑定、SwiftPM 编译与 ad-hoc 签名均成功，产出 `target/LidPop.app`（`arm64`）。
- ObjC IMP 探测片段已独立运行验证：正常态返回 `state = 5`，模拟 `handleStateUpdatedMsg:` 置为 `2` 后返回 `.unsupported`。

## 附：双实例重叠导致 BLE 广播静默（`RBSRequestErrorDomain Code=1`）

### 现象与触发路径

修完上面的经典蓝牙问题、换装新版本时又撞上了另一半镜像现象：「我的设备」恢复正常了，连上耳机也会弹，但「附近广播」页签彻底归零，一个包都收不到。用独立的 `CBCentralManager` 扫描却能立刻扫出上百条广播，说明系统蓝牙硬件和协议栈本身没问题。

排查后发现是**两个同 Bundle ID 的 LidPop 进程同时在线**惹的祸——当时旧版本还没退出，直接启动了新版本，两份进程重叠了约 4 秒。就算用户平时不手动多开，刚加的 `relaunchApp()` 用 `createsNewApplicationInstance = true` 先拉起新实例再退出自己，本质上也会主动制造同样的重叠窗口。

### `bluetoothd` 里到底发生了什么

对照系统日志和 `/usr/sbin/bluetoothd` 的实现，链路很直接：

1. 新进程初始化 CoreBluetooth 会话时，`bluetoothd` 不是按 PID 查进程状态，而是拿 `CFBundleIdentifier` 去调 RunningBoard 的 `[RBSProcessHandle handleForPredicate:predicateMatchingBundleIdentifier:]`。
2. 只要那个瞬间系统里有两个同 Bundle ID 的进程，RunningBoard 就会直接返错：`RBSRequestErrorDomain Code=1 ("Specified predicate matched multiple processes")`，系统日志里会看到连续的 `Error getting Application State for <private>: <private>, 1`。
3. `bluetoothd` 只在「找不到进程（code 3）」或「单进程且非前台应用」时才把 `appState` 设成 `0x20` 并走 `Overriding AppLaunchType to daemon`（`DMN:1`）；遇到其他错误（包括 code 1）一律兜底成 `0x01`。
4. 结果新进程的扫描会话被永久钉在 `DMN:0, FG:0, appState:01`。就算几秒后旧进程退干净了，`bluetoothd` 也不会重新把已经注册的会话升回 `DMN:1`。而 LidPop 是 `LSUIElement = true` 的菜单栏应用，不会切到前台，于是 BLE 扫描表面上还挂着，实际上一条广播都不会回调；经典蓝牙通道不吃这个状态，所以出现了「我的设备正常、附近广播全空」。

### 怎么修的

`LidPopApp.init()` 不能同步死等（会卡住 AppKit 向 LaunchServices 报到，反过来堵死旧进程 `openApplication` 的回调）。而且 `MacPlatformHal`、`BluetoothAvailabilityMonitor`、`BluetoothConnectionWatcher` 的初始化都不碰蓝牙 API，真正创建会话是从 `AppState.setupRuntime()` 开始的。所以在 `AppState.swift` 里 `setupRuntime()` 之前加了一层异步单实例交接：

- **普通冷启动**：没有其他同 Bundle ID 进程，也没带 `--wait-for-pid`，直接同步进 `setupRuntime()`，零延迟。
- **重启交接（`relaunchApp()`）**：拉起新实例时通过 `configuration.arguments` 传 `--wait-for-pid <旧PID>`。新进程在后台异步等旧实例彻底退出（每 50ms 轮询 LaunchServices 和 `kill(pid, 0)`）；超过 1.5s 旧实例还没退完就补发一次终止请求，最长等 5s。
- **手动重复启动**：没带 `--wait-for-pid` 却发现同 Bundle ID 还有其他进程，直接给旧实例发 `terminate()` 平滑顶掉它，同样等它退干净。
- **句柄清理缓冲**：确认旧实例全部退出后（包括重启交接进来时发现旧进程刚退完的情况），统一再缓冲 200ms 给 RunningBoard 清理进程句柄，然后才回主线程调 `setupRuntime()`。

`stopAndQuit()` 里会同步取消 `startupWaitTask`，防止交接等待还没结束就被要求退出时还继续往下初始化蓝牙。
