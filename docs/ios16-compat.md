# iOS 16.6.1 兼容分支（v17 / build 30）

本仓库基于 **CarWithin 官方 1.0.5 源码（tag `v1.0.5`，build 17）**，改动目标是让「本机 CarPlay」在
**iPhone 13 Pro / iOS 16.6.1 / TrollStore 未签名安装**上真正跑起来：

- 手机上能出画面、有伴音、触控可用；
- 浏览器接收端（`http(s)://<手机IP>:9889`）能出画面、声音回传、触控回传；
- H.264 与 H.265 都能连上；
- 长时间运行不再冻屏。

仓库历史追溯到 tag `v1.0.5` 为止都是原版；**最新一次 commit 是本分支的全部改动** ——
直接看那次 commit 的 diff，就是「相对原版 1.0.5 改了哪些」：**12 个源码文件修改 + 7 处新增**，
commit 共涉及 24 个文件（其余是 `README.md`、本文件与 `.gitignore` 的说明性改动）。

> 本仓库不含：官方 IPA、`App/BundledIdentity/` 下的三个身份文件（含私钥）、构建产物与运行日志。
> 上游：<https://github.com/xmz28/CarWithin>，许可 AGPL-3.0-only。

## 一、原版在 iOS 16.6.1 上为什么连不上

iOS 把「本机 CarPlay」当作一台真实车机在验收，配件侧只要有一处自相矛盾就立刻 `TEARDOWN`，
而且每一步的时序都有硬要求。实测（iPhone 13 Pro / iOS 16.6.1）撞到的五个坑：

| # | 现象 | 根因 |
|---|---|---|
| 1 | 收到 `0x4300` 后 iPhone 再也不发起 TCP 连接 | 配件在 Bonjour `_airplay._tcp` 通告上线**之前**就回复了 `0x4301`。成功样本里通告比 `0x4301` 早约 2 秒，失败样本都在同一秒内 |
| 2 | `pair-verify` 走完 M4，iPhone 直接关连接，永不发 `auth-setup` | 设备已配对时只会走 `pair-verify`。此时配件认不出控制端/沿用旧配对，iOS 便静默断链；必须按规范回「未知控制端」逼它改走 `pair-setup` |
| 3 | SETUP 成功、`/info` 也回了，随后立刻 `TEARDOWN` | `enabledFeatures` 里声明了 `altScreen` / `mainBuffered`，但 `/info` 只有一棵显示树 → 判定「合约违约」 |
| 4 | 选 H.265 就连不上（H.264 正常） | `/info` 声明了 `hevcInfo`，但 SETUP 的 `enabledFeatures` 没声明 `hevc`，两边不自洽 |
| 5 | 能用几分钟，然后画面冻住 / 静默掉线 | 控制面静默与浏览器端解码管线卡死都没有任何看门狗，只能靠人手动刷新或重启 |

## 二、逐文件改动清单

### 1. `App/SameDeviceProbe.swift`（+103 / -17）

- **`0x4301` 必须晚于 Bonjour 通告**：`_airplay._tcp` 上线后才回复启动请求，通告没到就先挂起
  （`pendingStart`/`bonjourReady`），并按 `cw.startDelayMs` 再延迟（默认 0ms，`/startdelay?ms=` 可调）。
- **修掉漏置 `requested` 的致命分支**：iOS 16 上控制连接可能先到（pair-verify 已通过），
  原逻辑此时直接 `return`，导致 `requested` 一直为 `false`，20 秒兜底定时器会把**已经全通**的会话杀掉。
- 调试开关：`cw.noWiFiGroup`（`0x4301` 不带 Wi-Fi 组）、`cw.loopbackAddress`（改告知 `127.0.0.1`）、
  `cw.randomDeviceID`（每次启动换新配件标识）。

### 2. `Sources/TDSCarKitCore/Pairing.swift`（+12 / -2）

`PairVerify` 遇到**不认识的控制器**时不再抛错断链，而是按规范回 `kTLVError_Unknown`
（`state=2` + `error=1`），iPhone 收到后会改用 `pair-setup` 重新配对。这一条是「静默停滞」的根因修复。

### 3. `App/NativeReceiver.swift`（+307 / -17）

- **一次性强制重配对**（`forgetArmed`）：只在**首次** `pair-verify` 生效一次，配对成功后立即复位。
  早期版本做成常开开关，第二次 verify 又被回「未知」，反而进入死循环。
- **控制面静默看门狗**：独立队列 3 秒一跳，用队列探针区分「iPhone 不再发数据」与「自己主线程卡死」；
  静默 10 秒告警，25 秒重建会话（受 `sameDeviceAttempts < 3` 限制，最多 3 次）。
- **`TEARDOWN` 不再无脑重连**：已经出过画面（`hadVideo`）时交给上层降级逻辑处理，避免和降级抢重连。
- 会话计数字段（`bytesIn/bytesOut/requestCount/didSetup/...`）用于 `/viewers`。

### 4. `App/CarPlayMediaSession.swift`（+34 / -4）

- SETUP 的 `enabledFeatures` **默认只回基础功能**（`viewAreas`；H.265 时额外加 `hevc`），
  不再声明 `altScreen`/`mainBuffered` —— 声明了就必须兑现双显示树，而 `/info` 给不出。
- 不再读取持久化的 `cw.limitedFeatures`：旧版本写坏的 `false` 会让每次会话都退回 full 而再次被拆。

### 5. `App/CarPlayInfo.swift`（+37 / -2）

- 把「编码降级」做成**运行时覆盖**（`effectiveCodec` / `omitHEVCInfo` / `codecDegradeStage`），
  降级真正改变 `/info` 的内容（原来改的是重试用的配置副本，`NativeReceiver` 按值捕获后看不到，白降级）。
- 级别：`0` 按设置 → `1` 去掉 `hevcInfo` → `2` 回落 H.264。

### 6. `App/ReceiverViewController.swift`（+232 / -18）

- **被拆后的阶梯降级**：同一设备最多重试 3 次，按 `0→1→2` 逐级降 H.265，不做无限重连。
- **屏幕尺寸自适应的破坏性修复**：延迟 1.5s→3s、阈值 4%→8%（`abs(a-b)*12 <= max`）、
  30 秒冷却、未出画且会话不足 25 秒不重启、统一受 `autoRestarts`（≤2）与开关约束
  —— 原来「刚连上就重启」的 39 秒掉线就是这里引起的。
- **启动日志只打一次**：`didRunStartup` 幂等守卫 + 通知先 remove 再 add + 定时器先 invalidate（外观瑕疵修复）。
- `modeChanged` 不再把「停止 CarPlay」按钮重置回 ▶︎。

### 7. `App/VideoOutputServer.swift`（+165 / -1）

- 诊断路由：`/log`、`/log.txt`、`/log.html`、`/logs`、`/rtsp`（整轮 RTSP 报文原文）、
  `/features`（`bit26`/`sessionFeatures`/`forceRepair`/编码覆盖/降级级别）、`/tune`、`/startdelay`、`/viewers`。
- **浏览器心跳 `hb` 落日志**：页面每 2 秒上报「已呈现帧数/就绪/暂停/缓冲/队列」，
  连续 4 秒不涨就在手机日志里打 `⚠️ 画面已 N 秒没有新帧`，恢复时再打一条 —— 冻屏从此有据可查。

### 8. `App/BrowserReceiverPage.swift` + `App/Localization/Receiver.en.html`（+80 / -3、+79 / -2）

- **按「浏览器真正呈现的帧」判冻屏**（`requestVideoFrameCallback`，回退 `getVideoPlaybackQuality`）。
  原看门狗只看 `currentTime`/缓冲滞后，而 Safari 的 MSE/H.265 管线卡死时 `currentTime` 照样在走，永远不触发。
- **自愈阶梯**（500ms 巡检）：3 秒无新帧 → 就地恢复（seek 缓冲末尾 + 重新要关键帧）；
  再 2.5 秒未恢复 → 重建播放器，MSE 第二次仍冻结则自动切 WebCodecs；2 分钟内 3 次 → 自动 `location.reload()`，
  并以 `sessionStorage` 限流（2 次 / 5 分钟）防死循环。
- MSE 裁剪保守化（关键帧 ≤ `now-4`、跨度 > 8 秒）+ 「播放位置不在任何 buffer range 内」检测。

### 9. 新增文件

| 文件 | 作用 |
|---|---|
| `App/AppLog.swift` | 进程内日志环形缓冲（3000 条），由自带 HTTP(S) 服务吐出，免 USB 抓日志 |
| `App/RTSPTrace.swift` | 整轮 RTSP 请求/应答原文（plist 转 XML、TLV8 转十六进制），`/rtsp` 下载 |
| `App/MainThreadWatchdog.swift` | 后台每秒 ping 主线程，卡住 >3 秒直接写 AppLog（否则日志「突然静止」会被误判成 iPhone 停发） |
| `App/NetworkSelfTest.swift` | 自检「本机经 AP 回连自身（hairpin）」是否被路由器禁止 |

### 10. `App/Info.plist`、`App/ReceiverConfiguration.swift`

- `CFBundleVersion` `17` → **`30`**（`CFBundleShortVersionString` 仍是 `1.0.5`）。
- 打开 `UIFileSharingEnabled` / `LSSupportsOpeningDocumentsInPlace`，可从「文件」App 导出日志。
- `deviceID` 改为 `var` 并抽出 `freshDeviceID()`，配合「每次换新配件标识」调试开关。

### 11. `build.sh` / `pack.sh`（新增）

原版只提供源码，本分支补上可直接产出 TrollStore 可安装包的脚本，两处关键点：

- 必须用 `-target` 而不是 `-scheme`：`-scheme` 会把 destination 解析成 macOS，编出 macos 的包；
- `ASSETCATALOG_COMPILER_APPICON_NAME=""`：本机没有 iOS 模拟器 runtime 时 `actool` 的 thinned 变体会报错，
  图标改由 `assets/` 注入（内容与官方包一致）；
- `pack.sh` 打未签名 IPA（`CODE_SIGNING_ALLOWED=NO`），TrollStore 自己签名才能装。

## 三、构建

```bash
# 0) 前置：完整 Xcode（仅 Command Line Tools 不行）
sudo xcode-select -s /Applications/Xcode.app

# 1) 回填身份文件（因含私钥，本仓库不含）
#    从官方 1.0.5 IPA 的 Payload/TDSCarKit.app/ 取出以下三个文件放入 App/BundledIdentity/
#      certificate.p7b  leaf.cer  private.x963

# 2) 编译 + 打包
./build.sh      # 产物 build/source/Release-iphoneos/TDSCarKit.app
./pack.sh       # 产物 CarWithin-1.0.5-fixed.ipa（未签名）
```

装到手机后，诊断入口（手机 IP 因机而异）：

```
https://<手机IP>:9889/           接收页面
https://<手机IP>:9889/log.html   实时日志
https://<手机IP>:9889/rtsp       整轮 RTSP 报文
https://<手机IP>:9889/features   会话功能位 / 降级级别
```

## 四、实测状态

环境：iPhone 13 Pro、iOS 16.6.1、TrollStore 未签名安装、Wi-Fi 伴音、浏览器接收（HTTP/HTTPS）。

- ✅ H.264 / H.265 均能建立会话并出画
- ✅ 声音、触控（手机端与浏览器端）正常，feedback 严格 2 秒
- ✅ 关键帧请求 88–107ms 返回，无 `TEARDOWN`，无发送积压
- ✅ 冻屏可自愈（浏览器端自动恢复 / 重建 / 刷新），手机日志留痕

## 五、已知遗留（未修）

1. `SceneDelegate.willConnectTo` 被多次调用，会产生多个界面实例（日志里「界面实例 1/2/3/4」）。
   已让启动日志只打一次，但重复注册通知/定时器的根因未除，目前无功能影响。
2. H.265 启动时 iPhone 晚约 5 秒才发 `/info`，期间 `setNightMode` 收到 408 → 启动慢 5 秒。
3. 音频流 100（Opus 24000/1ch）会被反复 `SETUP`/`TEARDOWN`，伴随 `Session activation failed`
   与 `后台保持恢复失败（音频路由变化）`，疑似音频路由抢占，与画面无关。

## 六、许可

本分支与上游一致，按 **AGPL-3.0-only** 分发；第三方组件许可见 `LICENSE`、`LICENSES/`、`THIRD_PARTY_NOTICES.txt`。
CarWithin 使用 iOS 私有接口，与 Apple 无官方关联，系统升级后可能需要重新验证。
