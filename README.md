# CarWithin · iPhone 13 Pro / iOS 16.6.1 兼容分支（v17 / build 40）

本文只回答三件事：**原版 1.0.5 在 iPhone 13 Pro + iOS 16.6.1 上为什么连不上**、**为了让它在 iOS 16.6.1 上真正跑通改了哪些地方**、**改完之后整套链路是怎么工作的**。

- 基线：上游 [`xmz28/CarWithin`](https://github.com/xmz28/CarWithin) 的 tag **`v1.0.5`（build 17）**，已核验与该版本源码逐字节一致
- 分支版本：`CFBundleShortVersionString = 1.0.5`、`CFBundleVersion = 40`（记作 v17 / build 40），只做 ad-hoc 预签（用于携带 Wi-Fi 授权），TrollStore 安装
- 实测环境：iPhone 13 Pro / iOS 16.6.1 / TrollStore 未签名 / Wi-Fi 伴音 / 浏览器接收端（Safari，HTTP 与 HTTPS 均测）
- 产品功能（各类仪表、CarLife、BMS 等）不在本文范围，见未改动的 `README.zh-CN.md` / `README.en.md`
- 本仓库**不含**：官方 IPA、`App/BundledIdentity/` 三个身份文件（含私钥）、构建产物、运行日志

---

## 一、原版 1.0.5 为什么在 iOS 16.6.1 上连不上

iOS 把「本机 CarPlay」当成一台**真实车机**在验收：配件侧只要时序不对或逻辑自相矛盾，它会直接拆会话，不降级、不重试、也不告诉你原因。原版在这台机器上有 4 个会让流程走不完的缺陷，和 1 个「能连上但活不久」的缺陷。

### 缺陷 1：`0x4301` 抢在 Bonjour 通告之前发出 —— 握手根本没开始

原版收到 iOS 的 `0x4300`（CarPlay 可用通知）后，**立即**回 `0x4301`（启动会话请求，里面带地址、端口、deviceID、Wi-Fi 组）：

```swift
// 原版 App/SameDeviceProbe.swift
if controlConnected || (!expectsLocalControl && requested) { return }
try requestSession(configuration)          // ← 立刻回 0x4301，没等任何事
```

而这时本机的 AirPlay 服务（`_airplay._tcp`）**可能还没在 Bonjour 上通告出来**，iOS 也还没完成服务发现。实测对照很干净：

- 成功的会话里，`_airplay._tcp` 通告比 `0x4301` **早约 2 秒**
- 失败的会话里，两者**落在同一秒内**

iOS 拿到一个「地址有了、但服务还查不到」的 `0x4301`，本次会话就直接作废：45 秒后 App 只能报「未收到 CarPlay 控制连接，请检查 Wi-Fi 名称和密码后重试」——这句提示其实是误导，密码是对的，是时序错了。

> 这是最致命的一处：它让后面的配对、SETUP、`/info` 一次都跑不到。

### 缺陷 2：`requested` 漏置 —— 20 秒兜底把已经全通的会话杀掉

同一个函数里还有一条 iOS 16 特有的顺序问题：**控制连接常常比 `0x4300` 先到**（pair-verify 已经过了）。原版在 `controlConnected == true` 时直接 `return`，却没有把 `requested` 置为 `true`：

```swift
if controlConnected || (!expectsLocalControl && requested) { return }   // requested 仍是 false
```

`start()` 里那个 20 秒兜底定时器只看 `requested`：

```swift
DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
    guard self.active, self.generation == run, !self.requested else { return }
    self.finish("会话启动超时（链路=…，认证=…，识别=…）")
}
```

于是**会话已经建立、甚至已经在出画面**，20 秒一到照样被自己拆掉，日志上表现为「链路/认证/识别全是 true，却报启动超时」。

### 缺陷 3：事件通道拒绝第二次连接 —— 关键帧、触控、夜间模式全部发不出去

iOS 16 的事件通道（加密 RTSP）行为是「**先连、断开、再连**」。原版的处理是「槽位里已有连接就拒绝新连接」：

```swift
// 原版 App/CarPlayMediaSession.swift
private func acceptEvent(_ connection: MediaTCPConnection) {
    guard event == nil else { connection.stop(); return }   // ← 第二次连接被拒
    ...
}
```

旧连接此时已经死了但槽位没被清空 → 新连接被拒 → `hasEventChannel` 永远 `false` → 所有经事件通道下发的命令全部失效：

- `forceKeyFrame`（关键帧请求）发不出去 → 浏览器/本机解码器拿不到 IDR，**卡在首帧或黑屏**
- `hidSendReport`（触控）发不出去 → **点了没反应**
- `setNightMode`、`requestSiri` 同样失效

### 缺陷 4：`pair-verify` 遇到不认识的控制器就抛错 —— 静默停滞

配件身份（`App/BundledIdentity/`）和 `receiverDeviceID` 是稳定的，所以 iPhone 侧会缓存上一次的配对记录；而 App 重装 / TrollStore 覆盖升级 / 清数据后，App 侧的配对库是空的。此时走到 `pair-verify`：

```swift
// 原版 Sources/TDSCarKitCore/Pairing.swift
guard let idData = sub[1], let id = String(data: idData, encoding: .utf8),
      let signature = sub[10], let trustedKey = lookup(id),
      trustedKey.isValidSignature(signature, ...) else {
    throw ProtocolError.malformed("untrusted controller or invalid signature")
}
```

按 AirPlay 规范，这种情况应回 `kTLVError_Unknown`（`state=2` + `error=1`），让客户端**改走 `pair-setup` 重新配对**。原版直接抛错、关连接，iPhone 那边表现为「verify 走完 M4 就断，永远不发 `auth-setup`」：日志不再增长，也没有报错，就是卡住。

### 缺陷 5：没有任何看门狗 —— 能连上，但活不久

前四条修完就能出画面，但原版对「静默失效」完全没有兜底：

- 控制面被 iPhone 静默断开（TCP 不报错、只是不再有 RTSP 请求）→ 画面冻在最后一帧，只能人工重启
- 浏览器端 Safari 的 MSE/H.265 解码管线卡死 → `currentTime` 照样在走，原看门狗（只看 `currentTime` + 缓冲滞后）永远不触发，只能手动刷新
- 屏幕尺寸自适应没有冷却和阈值 → 「重启 → 尺寸又变 → 再重启」叠出 39 秒黑屏

### 顺带说明两个「不是缺陷、但必须遵守」的约束

调试过程中我们踩过、也回退过，写在这里防止后来者改回去：

1. **`enabledFeatures` 不能声明 `altScreen` / `mainBuffered`。** 声明了就等于承诺「我有两条显示树」，而 `/info` 只给得出一块屏幕 → iOS 判**合约违约**，`/info` 之后 0.07 秒 `TEARDOWN`。原版是只回 `["viewAreas"]`（H.265 时加 `hevc`），这一点原版是对的。
2. **`/info` 的 `hevcInfo` 与 `enabledFeatures` 的 `hevc` 必须同时成立。** 只给 `hevcInfo` 不确认 `hevc`（或反之）同样是违约，H.265 会在 `/info` 后 0.07 秒被拆——这正是「选 H.265 就连不上」的直接原因。

---

## 二、为了让它在 iOS 16.6.1 上跑通，改了什么

全部改动集中在 12 个源码文件 + 7 处新增，逐条对应上面五个缺陷：

| # | 对应缺陷 | 文件 | 改法 |
|---|---|---|---|
| 1 | 缺陷 1 | `App/SameDeviceProbe.swift` | 新增 `pendingStart` / `bonjourReady` / `bonjourAt` / `attemptStart()`：收到 `0x4300` 只**挂起**，等 `bonjourDidRegister()`（`_airplay._tcp` 通告上线）后才回 `0x4301`；再按 `startDelay`（默认 0ms，`/startdelay?ms=` 可调）延迟。通告 1.5 秒还不上线则按原样兜底回一次，绝不无限等 |
| 2 | 缺陷 2 | `App/SameDeviceProbe.swift` | 控制连接先到的分支改为 `requested = true; return`，20 秒兜底不再误杀已通会话 |
| 3 | 缺陷 3 | `App/CarPlayMediaSession.swift` | `acceptEvent` 改成**顶替旧连接**（`if let old = event { old.stop() }`），事件通道槽位不再被死连接占死 |
| 4 | 缺陷 4 | `Sources/TDSCarKitCore/Pairing.swift` | 未知控制端不再抛错，按规范回 `TLV8 [6=2, 7=1]`（`kTLVError_Unknown`）；`App/NativeReceiver.swift` 配合做成**一次性**开关（`forgetArmed`，配对成功即复位），避免第二次 verify 又被回 Unknown 造成死循环 |
| 5 | 缺陷 5 | `App/NativeReceiver.swift` | 控制面静默看门狗：独立队列 3 秒一跳 + RTSP 队列探针（区分「iPhone 停发」和「自己主线程卡死」），静默 10 秒告警、25 秒重建会话（受 `sameDeviceAttempts < 3` 限制） |
| 6 | 缺陷 5 | `App/ReceiverViewController.swift` | ① 会话被拆后 `0→1→2` 阶梯降级（去 `hevcInfo` → 回落 H.264），同设备最多 3 次，不再无限重连；② 尺寸自适应：延迟 3 秒、阈值 8%（`abs(a-b)*12 <= max`）、30 秒冷却、未出画且会话 <25 秒不重启、统一受 `autoRestarts`（≤2）与总开关约束 |
| 7 | 缺陷 5 | `App/BrowserReceiverPage.swift` + `App/Localization/Receiver.en.html` | 冻屏判据改成「浏览器真正呈现的帧数」（`requestVideoFrameCallback`，回退 `getVideoPlaybackQuality`）；自愈阶梯：3 秒就地恢复 → 再 2.5 秒重建播放器 → MSE 二次冻结自动切 WebCodecs → 2 分钟 3 次自动刷新（`sessionStorage` 限 2 次/5 分钟）；MSE 裁剪保守化（关键帧 ≤ `now-4`、跨度 >8 秒） |
| 8 | 缺陷 1~5 的可观测性 | `App/VideoOutputServer.swift` | 新增 `/log`、`/log.txt`、`/log.html`、`/rtsp`（整轮 RTSP 原文）、`/features`（`bit26`/`sessionFeatures`/`forceRepair`/编码覆盖/降级级别）、`/tune`、`/startdelay`、`/viewers`；解析页面 2 秒心跳 `hb`，帧数 4 秒不涨就记「画面已 N 秒没有新帧」 |
| 9 | 诊断支撑 | 新增 `App/AppLog.swift`、`App/RTSPTrace.swift`、`App/MainThreadWatchdog.swift`、`App/NetworkSelfTest.swift` | 进程内日志环形缓冲（免 USB 抓 NSLog）、RTSP 报文留痕、主线程卡死告警（否则日志「突然静止」会被误判成 iPhone 停发）、本机经 AP 回连自身（hairpin）自检 |
| 10 | 编码一致性 | `App/CarPlayInfo.swift` | 编码降级改**运行时覆盖**（`effectiveCodec` / `omitHEVCInfo` / `codecDegradeStage`），让降级真正改变 `/info`（原来改的是重试配置副本，`NativeReceiver` 按值捕获后看不到，等于白降级） |
| 11 | 会话功能位 | `App/CarPlayMediaSession.swift` | `enabledFeatures` 默认取「iPhone 提议 ∩ {`viewAreas`, 必要时 `hevc`}」，与 `/info` 严格一致；不再读取被旧版本写坏的持久化开关 `cw.limitedFeatures`；保留 `/features?session=full` 做 A/B 对照 |
| 12 | 构建与版本 | `App/Info.plist`、`App/ReceiverConfiguration.swift`、新增 `build.sh` / `pack.sh` | `CFBundleVersion` 17→39（本分支逐版递增）；打开文件共享便于导出日志；`deviceID` 改为可变并抽出 `freshDeviceID()`；两个脚本用 `-target`（非 `-scheme`）、关签名、图标由 `assets/` 注入，`pack.sh` 末尾用 `Tools/CarWithin.entitlements` 做 ad-hoc 预签以携带 Wi-Fi 授权，产出 TrollStore 可装的 IPA |
| 14 | Wi-Fi 名称 / 信道 / 加密方式要手填 | 新增 `App/WiFiInfo.swift`、`App/ReceiverViewController.swift`、`Tools/generate_project.py` | 把上游一直关着的 `TDS_WIFI_NAME_DETECTION` 打开（`YES`），并加一层私有 `MobileWiFi` 读取。打开 Wi-Fi 设置页即自动读一次当前网络：名称、信道、是否开放都在界面上填好，密码仍为手动输入并保存到 Keychain；任何一层读取失败都退回原样手填，行为与改动前一致 |
| 13 | 「`0x4301` 被接受、iOS 却不拨号」 | `App/SameDeviceProbe.swift`、`App/ReceiverViewController.swift` | 控制连接等待从 45 秒压到 **8 秒**，超时后按阶梯自动重来（最多 2 轮，间隔 1.5 秒）：第 1 轮换配件标识 + 换 Wi-Fi 组策略 + **换对外名称与 RTSP 端口**，第 2 轮再换 AirPlay 身份 `pi`/`pk`。对外名称同一时刻同步用于 iAP2 识别名、`_airplay` 与 `_tds-carkit` 的 Bonjour 实例名，目的是让 iOS 不再命中「这台接收端上一次会话」的缓存 |

### 为什么会有第 13 条：一个只在特定状态下才出现的「iOS 不拨号」

真实日志（同一部手机、同一网络、同一组 SSID/密码/信道/地址）反复出现两种结果：

| 时间 | 现象 | 之后怎么好的 |
|---|---|---|
| 18:06 | iAP2 全过，`0x4301` 已发送，零 TCP 控制连接 | 什么都没改，重启 iPhone |
| 20:45 / 21:01（build 31 / 32） | 同上，换配件标识也无效 | 重装 / 重启 |
| 21:15 / 21:16（build 33） | 同上，第 1 轮换标识、第 2 轮连 `pi`/`pk` 都换过，仍然零 TCP | 在「设置」里**关一次 Wi-Fi**，21:23 立刻 pair-setup 成功 |
| 21:23（关 Wi-Fi 后） | `0x4301` 与 TCP 在**同一秒**完成，全程 1 秒内 | — |

判定依据（日志里可直接读）：

1. 等待期间两次采样本机地址（3 秒、6.5 秒），地址始终是 `192.168.10.2`、`10.24.6.192`，**没有变化**——iOS 连网卡都没碰过，说明它压根没尝试「加入这个 Wi-Fi」，因此与 SSID / 密码 / 信道 / 加密类型无关（旧文案「请检查 Wi-Fi 名称和密码」是误导，已改掉）。
2. 本机 hairpin 自检（经 AP 回连自己）成功，证明 7000 端口对 iPhone 是可达的。
3. `0x4301` 里的地址、端口、`deviceID` 与 iAP2 识别、`_airplay` TXT 完全自洽。

结论：卡住的是 iOS 侧的**会话记忆**（「这个网络里这台接收端上一次的会话」），它只在 iOS 自己重新关联 Wi-Fi 或重启时才作废。配件侧能做的只有一件事：**让 iOS 认不出这是「上一台」接收端**——于是有了「换标识 → 换 `pi`/`pk` → 换名称与端口」这条阶梯，把用户手工关 Wi-Fi 的动作自动化掉。

---

## 三、完整工作原理（iPhone 13 Pro / iOS 16.6.1 实测链路）

一句话概括：**CarWithin 在手机内部把自己伪装成一台 MFi 车机（iAP2 配件），让 iOS 的 CarPlay 栈主动把画面、声音、触控交给它；它再把画面转给本机屏幕和局域网浏览器。**

```mermaid
sequenceDiagram
    participant App as CarWithin
    participant EP as 本机配件端点(iAP2)
    participant iOS as iPhone 13 Pro / iOS 16.6.1
    participant S as AirPlay 服务(:7000)

    App->>EP: 创建配件端点(transportType=2) + presence
    EP->>iOS: iAP2 SYN / 链路建立
    iOS->>App: 0xAA00 请求证书 → 0xAA01 返回证书链
    iOS->>App: 0xAA02 挑战 → 0xAA03 私钥签名 → 0xAA05 认证通过
    iOS->>App: 0x1D00 → 0x1D01 配件识别 → 0x1D02 接受
    S-->>S: Bonjour 通告 _airplay._tcp
    iOS->>App: 0x4300 CarPlay 可用
    App->>iOS: 0x4301 地址/端口/设备ID/Wi-Fi 组（等通告之后）
    iOS->>S: TCP 连接 + POST /pair-setup、/pair-verify
    iOS->>S: POST /auth-setup（MFiSAP）
    iOS->>S: SETUP(无流) → eventPort/timingPort/enabledFeatures
    iOS->>S: GET /info → 显示树/功能位/hevcInfo
    iOS->>S: SETUP(streams 110/102/100) → 各流 dataPort
    iOS->>S: RECORD
    iOS->>App: 视频 TCP(加密) / 音频 TCP / 加密事件通道
    App->>iOS: forceKeyFrame、hidSendReport(触控)、setNightMode
    iOS->>S: POST /feedback（每 2 秒，带 NTP 时间）
```

### 阶段 0：把手机变成一台「配件」

- `DirectAccessoryTransport` 以 **传输类型 2（Wi-Fi 配件）** 创建本机配件端点，随后发 iAP2 `presence` 探测、`SYN` 建链（会话号由 SYN 载荷给出）。
- iAP2 消息按 `长度 | 0x40 | 序号 | 确认号 | 会话 | TLV 载荷` 收发，每包都要 ACK，长消息跨包重组（上限 65535 字节）。
- **认证**：iOS 发 `0xAA00` → App 回 `0xAA01`（`certificate.p7b` 拼出的证书链）；iOS 发 `0xAA02` 挑战 → App 用 `private.x963` 签名回 `0xAA03`；`0xAA05` = 认证通过，`0xAA04` = 被拒。
- **识别**：iOS 发 `0x1D00` → App 回 `0x1D01`（名称、型号 `CP-Receiver-1`、厂商 `OEM`、序列号、固件版本、语言，以及 USBHost / Bluetooth / **WiFiCarPlay** 三个传输组）→ `0x1D02` = 接受。

### 阶段 1：通告服务，然后才回 `0x4301`

- 本机 **AirPlay/RTSP 服务**默认监听 **7000**（`ReceiverConfiguration.port`，在输出设置里可改），并在这个端口上 Bonjour 通告 `_airplay._tcp`；`0x4301` 告诉 iOS 的就是这个端口。
- **浏览器接收页面是另一套监听器**：HTTP 默认 **9889**，HTTPS 默认 **9890**（`+1`，WebCodecs 需要安全上下文）。两套服务互不占用。
- iOS 认为 CarPlay 可用时发 `0x4300`（带各传输组及其能力值）。App 只把请求**挂起**，等 `_airplay._tcp` 通告真正上线（`bonjourDidRegister`）后才发 `0x4301`。
- `0x4301` 的内容决定了 iOS 往哪连：
  - group 0：地址
  - group 1：Wi-Fi 组（SSID、密码、信道、地址、加密方式）——不给这一组，iOS 不会尝试加入网络
  - 参数 2：端口（大端 4 字节）；参数 3：deviceID（MAC 形式）；参数 5：协议版本 `509.11`

### 阶段 2：配对与认证（RTSP over TCP）

iOS 连上 7000（控制端口）后，先走三段握手，正文均为 plist / TLV8：

| 端点 | 作用 | 实现 |
|---|---|---|
| `POST /pair-setup` | SRP-6a 配对（384 字节公钥，3072 位组），M1–M6 | `PairSetup` + `SRPServer` |
| `POST /pair-verify` | Curve25519 交换 + Ed25519 签名（M1–M4），派生会话密钥 | `PairVerify`；`Control-Salt` 派生控制通道读写密钥 |
| `POST /auth-setup` | MFiSAP：33 字节（版本 + 对端公钥），用 Curve25519 共享密钥经 `SHA1("AES-KEY")/SHA1("AES-IV")` 派生 AES-CTR，加密「对 `SHA256(双方公钥)` 的签名」+ 证书链回给 iOS | `MFiSAP` |

配对成功后，控制通道的请求/应答正文用 **ChaCha20-Poly1305**（`Control-Salt` 派生）加密。`/pair-setup` 完成或收到 Unknown 回执时，App 会把「强制重配对」开关复位——它只允许生效一次。

### 阶段 3：会话协商（SETUP → /info → SETUP → RECORD）

1. **`SETUP`（不带 `streams`）**：App 起事件监听器与时钟同步端口，回 `eventPort`、`timingPort`、`enabledFeatures`。
   - `enabledFeatures` 只回 `viewAreas`（H.265 时加 `hevc`）——这是**合约**：声明了 `altScreen`/`mainBuffered` 就必须兑现两条显示树，而 `/info` 只有一块屏，立刻违约。
2. **`GET /info`**：回二进制 plist，包含功能位图、显示模式与资源（一块显示、分辨率/刷新率/DPI）、音频格式表、`hevcInfo`（H.265 时）、`extendedFeatures`。iOS 也会在 body 里带上它关心的键，App 会把它逐条记进日志。
3. **`SETUP`（带 `streams`）**：为每条流分配端口
   - **110 视频**：回 `dataPort`，视频 TCP 由 iOS 主动连入
   - **100 / 102 音频**：回 `dataPort` + `controlPort` + `streamConnectionID`
   - 音频格式由 SETUP 的 `audioFormat` 位决定：AAC-LC（44.1k/48k，2ch）或 Opus（16k/24k/48k，1ch）。实测这台机器上是 102 = AAC-LC 44100 Hz / 2ch、100 = Opus 24000 Hz / 1ch（含麦克风/电话方向，这类流不转发给局域网）
4. **`RECORD`**：iOS 开始推流。

### 阶段 4：三条数据面

**① 视频（流 110，独立 TCP）**
每帧 = **128 字节头 + body**：

- `header[4] == 0`：加密帧。`ChaCha20-Poly1305`，密钥由 `DataStream-Salt<connectionID>` 派生，nonce = 4 字节 0 + 8 字节小端计数器，AAD = 整个 128 字节头
- `header[4] == 1`：配置记录（`avcC` / `hvcC` 参数集），也可能出现只有头、没有 body 的空记录（此时沿用上一份参数集，不能当错误断开）

解密后的载荷统一转成 **Annex-B 访问单元**（H.264 以 NAL 5 为随机接入点；H.265 以 NAL 16–21 为随机接入点，含 IDR 19/20），交给下游。

**② 音频（流 100 / 102）**
同样走独立 TCP + 控制端口；`CarPlayAudio` 用 `AVAudioConverter` 把 AAC / Opus 解成 PCM。通话、Siri 相关的流（`audioType` 为 telephony / speechrecognition）留在 iPhone 上，不往局域网送。

**③ 事件通道（加密 RTSP，双向）**
密钥由 `Events-Salt` 派生。iPhone → App 是 RTSP 应答；App → iPhone 是 `POST /command` + plist：

| 命令 | 用途 |
|---|---|
| `hidSendReport` | 触控（最多 10 指全量上报，缺失的槽位即抬起）、按键 |
| `forceKeyFrame` | 让 iPhone 立刻编一个 IDR/IRAP（CarPlay 只在开流时给一个关键帧，解码恢复和后来加入的浏览器全靠它） |
| `setNightMode` | 白天/夜间外观 |
| `requestSiri` | 起 Siri |

同时 iPhone 每 2 秒 `POST /feedback`，App 回各音频流状态 + `timing` 端口的 NTP 时间戳，用来维持音视频同步。

### 阶段 5：输出到本机屏幕与浏览器

- **本机**：Annex-B → `CMSampleBuffer` → `AVSampleBufferDisplayLayer`（`H264Surface`）直接显示；触控经 `hidSendReport` 回传。
- **浏览器**：`/stream` WebSocket。先发 `hello`（页面版本、编解码、参数集、是否开音频），随后逐帧推 **AVCC 格式**（长度前缀 + 参数集）；
  - 兼容模式用 **MSE**（按关键帧切成 fMP4 分段喂 `SourceBuffer`）
  - 支持时用 **WebCodecs** 逐帧解码（`VideoDecoder` + canvas）
  - 音频以 PCM 随 WebSocket 下发，页面用 WebAudio 播放
  - 触控/按键从页面 `{type:'touches'}` 回传到 App，再转成 HID 报告
  - 页面每 2 秒上报心跳 `hb`（已呈现帧数、就绪态、暂停、缓冲、队列、追加中），手机侧据此判断「是我没发，还是浏览器没画」

### iOS 16.6.1 上必须记住的三个行为

1. **事件通道会「先连、断、再连」**：必须允许顶替旧连接，否则命令通道永久失效（缺陷 3）。
2. **控制连接可能早于 `0x4300`**：判断「会话是否已建立」不能只看 `requested`（缺陷 2）。
3. **`/info` 可能晚到**：H.265 时 iPhone 大约晚 5 秒才发 `/info`，这期间 `setNightMode` 会收到 408——属于正常时序，不是故障（启动会慢 5 秒，见遗留问题）。

---

## 四、构建与安装

```bash
# 前置：完整 Xcode（只有 Command Line Tools 不行）
sudo xcode-select -s /Applications/Xcode.app

# 回填身份文件（因含私钥，本仓库不含）
#   从官方 1.0.5 IPA 的 Payload/TDSCarKit.app/ 取出以下三个文件，放入 App/BundledIdentity/
#     certificate.p7b   leaf.cer   private.x963

./build.sh     # → build/source/Release-iphoneos/TDSCarKit.app
./pack.sh      # → CarWithin-1.0.5-fixed.ipa（ad-hoc 预签 Wi-Fi 授权，TrollStore 装机时保留）
```

`pack.sh` 在打包前会用 `Tools/CarWithin.entitlements` 做一次 ad-hoc 签名（`codesign --force --sign - --entitlements`）。
这一步不是为了「让系统信任」——签名的信任仍由 TrollStore 的 CoreTrust 绕过负责——而是为了把
`com.apple.developer.networking.wifi-info` 和 `com.apple.wifi.manager-access` 写进 Mach-O，
因为 TrollStore 装机时读的是二进制里已有的 entitlements。手工打包时这一步不能省，否则 Wi-Fi 自动读取会退化成手动填写。

`build.sh` 有两处不能改的写法：必须用 `-target`（用 `-scheme` 会把 destination 解析成 macOS，编出 macos 包）；必须 `ASSETCATALOG_COMPILER_APPICON_NAME=""`（本机没有 iOS 模拟器 runtime 时 `actool` 的 thinned 变体会报错），图标改由 `assets/` 注入。

### 关于把本仓库公开 / 对外分发

- 本仓库**只放源码**，不含任何可安装的 IPA（`.gitignore` 已忽略 `*.ipa` 与 `App/BundledIdentity/`）。
- `App/BundledIdentity/` 里的 `certificate.p7b` + `leaf.cer` + `private.x963` 是**Apple 签发的真实 MFi 配件凭据（含私钥）**，属于 Apple 机密材料。不要提交到任何公开仓库，也不要把它们打进对外分发的 IPA —— 这会直接导致仓库被投诉下架，账号也会受牵连。
- 需要装到手机上时，按上面的流程**本地编译** `./pack.sh` 产出 IPA，自己安装；把 IPA 转给别人时同样要留意它内部已带身份文件（`Payload/TDSCarKit.app/` 下那三个），不适合公开发布。
- 别人 clone 本仓库后照第四节走一遍即可得到同样的包，唯一缺的是这三个身份文件：从自己持有的官方 1.0.5 IPA 里取即可。

## 五、诊断入口（手机 IP 因机而异）

| 地址 | 内容 |
|---|---|
| `https://<IP>:9889/` | 浏览器接收页面 |
| `https://<IP>:9889/log.html` | 实时日志（免 USB） |
| `https://<IP>:9889/log.txt` | 纯文本日志（抓取时别用 `--max-time` 截断） |
| `https://<IP>:9889/rtsp` | 整轮 RTSP 请求/应答原文（plist 转 XML，TLV8 转十六进制） |
| `https://<IP>:9889/features` | 当前会话功能位、编码覆盖、降级级别 |
| `https://<IP>:9889/viewers` | 每个浏览器接收端的实时状态（帧数、心跳、缓冲） |

## 六、Wi-Fi 名称 / 信道 / 加密方式的自动读取（build 36）

需求：**打开设置就自动填好当前连着的 Wi-Fi 名称，自动带出信道和加密方式；密码保持手动输入并保存；开放网络的交互维持原样。** 结论是可以做，但要分清哪些是公开能力、哪些只能走私有接口。

| 信息 | 能不能自动拿到 | 来源 |
|---|---|---|
| SSID（名称） | 能，但要授权 | 公开：`CNCopyCurrentNetworkInfo` / `NEHotspotNetwork.fetchCurrent`。两者都要求签名里带 `com.apple.developer.networking.wifi-info`；`NEHotspotNetwork` 还要求定位授权（“使用 App 期间”）并提供精确位置 |
| 加密方式 | 能 | 公开：`NEHotspotNetwork.securityType`（iOS 15+，返回 开放 / WEP / WPA·WPA2·WPA3 个人级 / 企业级）。它同时决定「开放网络（无密码）」开关 |
| 信道 | **公开接口拿不到** | 只有私有 `MobileWiFi.framework` 的 `WiFiNetworkGetChannel` 能给，读的是 `WiFiChannel` 的 `_channel` 整数 |

实现方式（`App/WiFiInfo.swift`）：

1. 打开 Wi-Fi 设置页、以及系统上报 Wi-Fi 变化时各读一次；读取在后台队列，界面不等它。
2. 顺序：`CNCopyCurrentNetworkInfo` → 私有 `MobileWiFi` →（都不行才）`NEHotspotNetwork`。日志里每条会写清楚「谁成功、谁为什么没数据」（`Wi-Fi 探测：…`）。
3. 私有那条带崩溃兜底：调用前后在 `UserDefaults` 写一个标记并同步落盘，下次启动发现标记还在 ⇒ 说明上次是被系统终止的，**自动永久停用私有来源**并记一条日志，之后只用手动信道，不再重复崩。
4. 绝不覆盖人写的东西：名称只在「空着 / 还是上次自动填的 / 还是已保存的预设名」时才改，用户手打字后（`ssidTypedByUser`）一律不动，除非自己点「读取当前 Wi-Fi」；信道只在没被手改过时才改；**密码字段永远不自动改写**，「开放网络」开关也只在不涉及已有密码时才会自动勾——避免探测误判把存好的密码当空密码写回去。
5. 密码依旧手动输入 + 存 Keychain；换到另一个 SSID 时会自动把该 SSID 存过的密码带出来（原有逻辑）。

读到之后填进界面的文案是 `已读取当前 Wi-Fi：E2633，信道 149，加密网络`；如果当前网络和已填名称不一样，只提示、不擅自改：`当前 Wi-Fi 是「XXX」，与已填名称不同。点「读取当前 Wi-Fi」可换成它`。

### build 35 实测：三条来源全部空转，原因是缺授权

build 35 装到机器上，打开设置页的日志是：

```
Wi-Fi 探测：CNCopyCurrentNetworkInfo：没有数据（缺 wifi-info 授权，或当前不在 Wi-Fi 上）
Wi-Fi 探测：私有 MobileWiFi：可加载但没有返回网络信息（可能缺少 com.apple.wifi.manager 权限）
Wi-Fi 探测：NEHotspotNetwork 也没有数据（需要 com.apple.developer.networking.wifi-info 授权 + 定位授权）
```

三条来源需要的都是**签名里的授权项**，而当时的包是完全未签名的（`code object is not signed at all`）。TrollStore 给这种包只补一份默认授权（`application-identifier=TROLLTROLL.*`、`get-task-allow`、`keychain-access-groups`、`container-required`），里面没有 Wi-Fi 相关的两条。所以功能退化成手动填写——这符合预期，但也说明「不补授权就永远读不到」。

顺带查出 build 35 自己的一个 bug：`WiFiManagerClientCreate` 真实签名是**两个**参数 `(CFAllocatorRef, WiFiManagerClientType)`，build 35 只声明了一个，第二个寄存器里是随机值，函数拿不到合法 type 就返回 NULL。也就是说那句「可加载但没有返回网络信息」未必是授权问题，先得把调用改对。

### build 36 的做法：把授权预签进二进制，让 TrollStore 原样保留

TrollStore 装机时不是「一律使用默认授权」：它用 `SecCodeCopySigningInformation(..., kSecCSRequirementInformation)` 从**二进制已有的签名**里 dump 出 entitlements，再拿这份 entitlement 重签（见 TrollStore `RootHelper/main.m` 的 `dumpEntitlementsFromBinaryAtPath` → `signAdhoc`）。所以只要打 IPA 之前把授权写进 Mach-O，装机后就会带过来。

`Tools/CarWithin.entitlements`：

| 键 | 作用 |
|---|---|
| `com.apple.developer.networking.wifi-info` | `CNCopyCurrentNetworkInfo` 与 `NEHotspotNetwork.fetchCurrent` 的准入条件 |
| `com.apple.wifi.manager-access` | 私有 `MobileWiFi` 的准入条件（注意是 `manager-access`，不是 `manager`），信道只能从这里拿 |
| `application-identifier` / `com.apple.developer.team-identifier` / `get-task-allow` / `keychain-access-groups` | 与 TrollStore 的默认值**逐字一致**。这四项是给钥匙串用的：AirPlay 身份 `pi`/`pk` 和已保存的 Wi-Fi 密码都存在钥匙串，标识一变就读不出来（等于每次都要重新配对）。 |

`pack.sh` 在 zip 之前多一步：

```bash
codesign --force --sign - --entitlements Tools/CarWithin.entitlements out/Payload/TDSCarKit.app
```

几个坑：

- entitlements 文件里**不能写 XML 注释**，`codesign` 用的 AMFI 解析器会报 `AMFIUnserializeXML: syntax error`，非要写在 README 里。
- 这一步产出的是 ad-hoc 签名（`Signature=adhoc`），TrollStore 会整包重签，不影响安装；但 `codesign -v` 必须能过，否则 TrollStore 读不出授权，会退回默认值。
- 装完先看日志第一行 `Wi-Fi 探测：授权自检：networking.wifi-info=有，wifi.manager-access=有`。这是 App 用 `SecTaskCopyValueForEntitlement` 自查的（iOS SDK 没公开头文件，靠 `dlsym` 现取）。写「无」就说明授权没带过来，功能会继续退化成手动填写，不会崩。
- 定位授权也是硬条件（只有 `NEHotspotNetwork` 那条需要）。日志里现在会打 `Wi-Fi 探测：定位授权 使用 App 期间允许 / 已拒绝 / 尚未询问`。`MobileWiFi` 那条**不需要**定位，所以即使定位被拒，名称和信道仍可能读到。

> 注释：`CNCopyCurrentNetworkInfo` 自 iOS 13 起还要求「定位授权 / 已启用 VPN / 由本 App 通过 `NEHotspotConfiguration` 配置的网络」三者之一；本 App 走的是定位授权这条路。

---

## 七、实测状态（iPhone 13 Pro / iOS 16.6.1）

- H.264 与 H.265 均能建立会话并出画
- 声音、触控（手机端与浏览器端）正常；`/feedback` 严格 2 秒一次
- 关键帧请求 88–107 ms 返回；无 `TEARDOWN`；无发送积压
- 冻屏可自愈（浏览器端就地恢复 / 重建 / 自动刷新），手机日志留痕
- 但「启动时 iOS 不拨号」仍会偶发（见第七节第 1 条）：同一部手机、同一组参数，关一次 Wi-Fi 前后结果完全不同；build 34 起由自动阶梯尝试自愈

## 八、春风仪表（PXC）连接的失败点（build 37）

春风走的是另一套协议：iPhone 当服务端监听 10922（控制）/10921（媒体）/10920（视频），
先往仪表 `:10930` 发探测帧，仪表同意后反过来连回这三个端口，最后在 10920 上逐帧“拉”裸 H.264。
2026-11-28 10:17 用春风 5 寸（CFDL16，HUID `6GUFA3270100242`）实测，两组问题都出在这条链路上。

### 1. 媒体配置被我们自己拒掉（已修）

日志里第一处红字是：

```
春风 5 寸 TCP10921 链路中断：PXC 协议：春风媒体尺寸、帧率或编码格式无效
春风 5 寸输出失败：PXC 协议：春风媒体尺寸、帧率或编码格式无效
```

`validatedMediaSize` 把仪表下发的 12 字节按「宽 u16 / 高 u16 / 帧率 u32 / 编码器 u32」硬解，
四项里只要有一项出范围就抛错、整条会话结束。仪表那边收到的是「手机拒绝了配置」，于是关掉 10921。

build 37 把它改成**读得出就按它给的、读不出就用机型预设尺寸继续**：

- 尺寸不在 240–1920 / 240–1080 ⇒ 用预设（5 寸 800×384、6.2 寸 1024×512）继续，并记一条「注意」；
- 帧率为 0 或超过 60 ⇒ 用预设帧率；
- 编码器不是 0/2 ⇒ 按 H.264 归一化（本机本来就只编 H.264）；
- 只有连 8 字节都不到的载荷才真算错。

同时把**原文十六进制整条写进日志**（`媒体配置原文 12 字节：…`）。这条比任何猜测都值钱：
下一轮日志能直接看出仪表到底发的是宽高优先、编码器优先，还是大端。

### 2. iPhone 迟迟不请求视频流（已加诊断，待实测确认）

同一个日志里还有一处沉默：`已接受 CarPlay RECORD，正在等待视频` 之后 40 秒只有 `/feedback`，
连 `视频监听器已在端口 … 就绪` 都没有。而 21:23 成功那次，RECORD 之后 1 秒内就走完了
「音频流 102 → 视频流 110」。差别只有两个：

| | 21:23 成功 | 10:17 春风 5 寸 |
|---|---|---|
| 编码 / 尺寸 | H.265 1280×720@60 | H.264 800×386@30 |
| 音频 | 已启用，`/info` 里 9 种音频格式、资源 2 个 | 已关闭（「声音输出」= 手机扬声器），0 种音频格式、资源 1 个 |

`CarPlayInfo` 里那条注释（无线 CarPlay 的每个交互类目都要求压缩音频编码）就是当初踩过的坑。
**当前最可疑的是「音频格式 0 种」导致 iPhone 不进入媒体协商**，其次是 800×386 这个高度不被接受。

build 37 加了 8 秒诊断：RECORD 之后 8 秒还没有一个访问单元，就写一行
`iPhone 一直没有请求视频流（RECORD 后已等 8 秒）：…`，并把上面两个可能原因列出来。

build 38 直接按下表处理，不再要求用户手动改设置：**春风模式下无论「声音输出」选什么，都向 iPhone 声明音频编码**
（`declaresAudio`）。声音的实际去向仍按设置走，变的只是 `/info` 里声明什么。启动日志会写一行
`春风模式下仍向 iPhone 声明音频编码：…` 说明这件事。

同时补了两条能分清「卡在哪一侧」的日志：

- `仪表开始逐帧拉画面` —— 仪表第一次发 114；没有这条，说明它连拉都没开始（卡在 PXC）。
- `已协商完、仪表也在拉画面，但 CarPlay 10 秒没送来一帧` —— 结构说明问题在 CarPlay 一侧。

## 九、「iPhone 在 auth-setup 之前挂断」的根因（build 38）

10:36 那次换上 build 37 后，问题从「没有画面」变成了「根本走不到 SETUP」，四轮一模一样：

```
POST /pair-verify [37 字节] → 已按「未知控制端」回复，等 iPhone 改用 pair-setup 重新配对
POST /pair-setup … 状态 1 → 3 → 5，Pair-Setup 已完成
POST /pair-verify → Pair-Verify 已通过，已启用加密控制
控制连接结束：对端正常关闭 … 阶段 已验证未认证        ← 就在这儿挂断
```

### 为什么会挂断

`NativeReceiver` 里有一个「假装不认识这个控制端」的开关（`forgetArmed`），**每次监听器就绪都被重新武装**。
原本的用意是：让 iPhone 重跑一次 pair-setup，绕开「沿用旧配对会被挂断」的老毛病。但它有两个后果：

1. 每次启动都会先拒一次 verify —— 包括 iPhone 明明配得好好的那种，于是正常会话也被拒。
2. 拒完再配对，iPhone 虽然走完了 pair-setup + pair-verify，**却在 auth-setup 之前直接 FIN**。
   10:36 的四轮（含第 3 轮换了 pi/pk 之后）全部如此，说明一旦拒过，这一轮就废了。

对照两次真正走通的会话（21:23、10:17）有个共同点：**控制连接的第一条请求就是 `POST /pair-setup`**，
也就是 iPhone 手上根本没有这台接收端的配对记录，它自己主动重新配对。凡是「我们先拒一次」的，
一条都没走通。

### build 38 的做法

| 改动 | 说明 |
|---|---|
| 删掉 `forgetArmed` / `rearmForget` | 不再「先拒一次」。`/features?repair` 保留但已停用，读了不生效 |
| 只在真的没有记录时回「不认识」 | 本机钥匙串里查不到该控制端才回 `kTLVError_Unknown`，让 iPhone 自己改走 pair-setup |
| 公钥对不上也回「不认识」 | 以前直接抛错（连接被拆、日志看不出原因）；现在等同于「没记录」，走同一条重配路 |
| 新增自愈：换 pi/pk 重来一次 | 收到「verify 过了、auth-setup 没来」的挂断时，自动换掉 AirPlay 接收端身份并重启（每次启动最多一次）。iPhone 手上一份记录都没有时会自己发 pair-setup，这条路实测能走到 RECORD |

日志对应关系：

- 正常：`Pair-Verify 已通过` 之后紧接 `POST /auth-setup` → `SETUP`。
- 需要自愈：`会话在 pair-verify 之后、auth-setup 之前被 iPhone 关掉：这一轮已经废了，准备换接收端身份重来`
  → 2 秒后重启，日志里会再出现一次 `本轮更换 AirPlay 接收端身份（pi/pk）：已重置`。
- 自愈也不管用：`已经换过接收端身份，iPhone 仍在 auth-setup 之前挂断` —— 这就只能是 iOS 侧会话状态卡住，
  点「停止 CarPlay」重来一次，或关一次 Wi-Fi。

---

## 十、build 39：夜间模式「确认才算成功」+ 音频路由提前（2026-11-28）

build 38 之后链路本身已经通了（13:39 实测：pair-setup → pair-verify → auth-setup → SETUP → `/info` → RECORD → 300 帧送仪表 → 后台继续），这一版只修「日志说成功、实际没成」的两处。

### 1. 夜间模式：408 被当成成功

- 现场：`13:39:01` 发 `POST /command`（setNightMode）→ `13:39:06` 回 `408`，响应里连 CSeq 都没有（超时响应）；日志却照样打了「已通知 iPhone 切换为白天外观」。
- 根因：iPhone 要等到 `/info` 之后才开始处理事件通道，在那之前发的第一条命令一定过期作废；`flushNightMode()` 以「写进 TCP」为成功标志，写完就清掉待发值，于是永不重试。
- 修法：拆成三态——`nightModeTarget`（目标）/ `nightModeConfirmed`（已确认）/ `nightModeInFlight`（在途 CSeq）。只有回 `200` 才清目标并打「iPhone 已确认切换为…外观」；非 200 记一次被拒、1.5 秒后重发；8 秒无回音兜底重发；最多 3 次后放弃并说明「本次会话沿用 iPhone 自己的外观」。
- 附带：事件应答日志会带命令归属；`408` 这种没有 CSeq 的响应，在只有一条在途命令时直接认领给夜间模式。

### 2. 音频：首包才改路由，等于当场拆自己的流

- 现场：`音频流 102 已就绪（AAC 44100/2ch）` → `音频状态：数据包=1` → 一秒后 `TEARDOWN streams=[102]` → `SETUP 100（Opus 24000/1ch）` → 再 `TEARDOWN [100]`。整段只收到 1 个音频包，扬声器全程无声。
- 根因：`overrideOutputAudioPort(.speaker)` 与类别切 `.playAndRecord` 发生在「收到第一个 RTP 包」那一刻，路由变动正好落在 iPhone 建流的窗口里；CarPlay 判定本机音频路没了，当场拆流。
- 修法：新增 `CarPlayAudio.prepareOutputRoute()`，提前到初始 SETUP（离音频协商约 5 秒）一次性做完：用例 `.playAndRecord` + 激活 + **无条件**挂上 `overrideOutputAudioPort(.speaker)`。这里必须无条件——CarPlay 是等到音频流协商那一刻才把整机输出切到 CarAudio，按「已经是 CarAudio 才抢」判断必然扑空。首包时只剩 `activateOutputRoute()` 的幂等复查；释放音频会话时清掉「已准备」标记，下一次会话重新准备。
- 期望日志：`音频输出已提前改到 iPhone 扬声器（在 iPhone 协商音频流之前），当前路由：…`。若首包时仍出现 `本机音频避开 CarPlay 路由`，说明 CarPlay 把 override 抢回去了，下一步要加路由变化监听。

---

## 十一、build 40：语音流不起麦 + 尺寸对齐 800×386（2026-11-28）

14:00 这一轮画面完全正常（pair-setup → verify → auth-setup → SETUP → `/info` → RECORD → 持续 30 秒），但暴露出三件事。

### 1. 语音流把麦克风打开了，画中画因此没自动起

- 现场：`SETUP 100（Opus 24000/1ch，带 dataPort）` → `Opus 麦克风已启动` → 20 秒后切后台时 `iOS 未自动开启画中画`。上一轮 13:39 同样的 100 没有起麦，画中画正常起来。
- 根因：`requestsMicrophone` 命中（audioType 属 default/telephony 且带输入口）就创建 `NativeMicrophone`。应用在后台一边录音一边播画面时，iOS 不自动启动画中画；顺带状态栏还会亮橙点。
- 修法：`CarPlayAudio` 一律 `microphonePort: nil`，不再建麦；命中时只打一行「iPhone 请求了语音上行…本次不启用麦克风」。语音类目（Siri/通话）本来也走不通——流在回包后 0.2 秒就被拆了。

### 2. 音频流 100 仍然被秒拆，但这次有据可查

- 现场：`音频流 100 已就绪` → `音频流 100 回包…` → **0.2 秒后** `TEARDOWN streams=[100]`，此时一个音频包都没进来；`音频状态：数据包=1` 是拆流后从 socket 缓冲里读到的残留包。
- 新增诊断：把 iOS 发来的媒体流请求**全字段**写一行（`媒体流 100 请求字段：audioFormat=…, audioType=…, dataPort=…, input=…, type=…`），并在回包后补一行「回包只含 type/dataPort/controlPort/streamConnectionID，未声明输入口」。下一轮如果还是秒拆，靠这两行就能判断是不是回包缺字段。

### 3. 仪表尺寸不再压成 16 对齐：800×386 原样回

- 现象：仪表请求 800×386，我们回 17 回的是 800×384，编码也是 384；实机上左右两侧各被裁掉一点（右侧「未在播放」卡片的圆角看不到）。
- 根因：`pxcWidth/pxcHeight` 用 `& ~0xF` 对齐到 16，386 被压成 384。仪表接到的画面比它要的少 2 行，按自己窗口「填满高度」缩放时宽度同步放大 0.5%，左右各裁 1–2 px；如果窗口比 800 窄，这个比例会被放大。
- 修法：改成只取偶（H.264 4:2:0 的唯一要求），仪表要多少就回多少——5 寸 800×386，6.2 寸 1024×515 取偶成 1024×516。`fittedImage` 因此不再缩放（源就是 800×386），画面不再有那 2 行黑边。

### 4. 夜间模式只在界面真正 active 时下发

- 现场：`14:00:50 夜间` / `14:00:53 白天` 三秒内来回一次——按 Home 的瞬间 App 是 `.inactive` 而不是 `.background`，原有守卫没挡住，iOS 在应用切换器里翻转明暗就被当成了用户意图。
- 修法：`traitCollectionDidChange` 里加 `applicationState == .active`；用户主动切换外观（分段控件）和启动时的首次下发不受影响。

---

## 十二、遗留问题

1. **偶发「iOS 不拨号」仍需手工关一次 Wi-Fi**（21:15 / 21:16 日志）。build 34 把「换标识 / 换 `pi`/`pk` / 换名称与端口」做成自动阶梯（每次启动最多 2 轮，每轮 8 秒），目标是把这个手工动作省掉；若第 2/3 轮能自己连上，日志里会看到「本轮对外名称改为「CarWithin (2)」…」紧跟「收到控制连接」。若三轮都失败，说明只能由 iOS 自己清，仍需关一次 Wi-Fi 或重启 iPhone。
2. `SceneDelegate.willConnectTo` 被多次调用，会产生多个界面实例（日志里「界面实例 1/2/3/4」）。启动日志已做到只打一次，重复注册通知/定时器的根因未除，目前无功能影响。
3. **iPhone 约晚 5 秒才发 `/info`**（H.264 与 H.265 都这样），这 5 秒是 iPhone 自己的节奏，改不了；build 39 之后夜间模式不会在这段空窗里被丢掉，只是首帧时间仍是约 6 秒。
4. **音频流 100 在回包后 0.2 秒被 iPhone 拆掉**（14:00 实测，一个包都没进来）。build 39 的路由提前没能救它，build 40 改为「不起麦 + 全字段日志」：先排除回包缺字段，再看 iOS 是按什么 audioType 协商的。若日志显示请求里确有 `input`/`dataPort` 而我们没声明输入口，下一步就在回包里补输入端口；若字段一致仍被拆，就走 /info 换音频格式组合做 A/B。
5. Wi-Fi 信道仍未读到（`私有 MobileWiFi：成功…信道 未知`）：私有 `WiFiNetworkGetChannel` 取不到值，0x4301 里的「信道 36」是界面默认值。下一步需要一版只打诊断日志的包，把返回对象的类名/ivar 表写出来再定符号。

## 十三、许可

与上游一致，**AGPL-3.0-only**；第三方组件见 `LICENSE`、`LICENSES/`、`THIRD_PARTY_NOTICES.txt`。CarWithin 使用 iOS 私有接口，与 Apple 无官方关联，系统升级后可能需要重新验证。
