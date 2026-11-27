import Foundation

/// Main-queue session for the direct accessory transport.
final class SameDeviceProbe {
    private let transport = DirectAccessoryTransport()
    private var parser = IAP2Parser()
    private var generation = UUID()
    private var active = false
    private var linked = false
    private var authenticated = false
    private var identified = false
    private var sequence: UInt8 = 0x10
    private var acknowledgement: UInt8 = 0
    private var lastPayloadSequence: UInt8?
    private var session: UInt8 = 1
    private var identity: AccessoryIdentity?
    private var configuration: ReceiverConfiguration?
    private var messageBytes = Data()
    private var requested = false
    private var controlConnected = false
    private var expectsLocalControl = true
    /// The _airplay._tcp record must already be on the wire before 0x4301 is answered.
    private var bonjourReady = false
    private var bonjourAt: TimeInterval?
    private var pendingStart: ReceiverConfiguration?
    private var resentAfterBonjour = false
    private var fallbackScheduled = false
    private var delayScheduled = false
    /// 实测：成功的两次会话里，AirPlay 服务通告比 0x4301 早约 2 秒；失败的都在同一秒内。
    /// iOS 需要这段时间完成服务发现，第一次回复 0x4301 若太早，本次会话就直接废掉。
    var startDelay: TimeInterval = 2.0
    /// 默认 2000 毫秒，可用 /startdelay?ms=N 调试。
    static func configuredStartDelayMs() -> Int {
        // 通告已经由「创建配件端点」这一步先等到了，回复 0x4301 不再需要额外等待，
        // 越接近 iOS 的 0x4300 越好（成功样本里回复都在 0-1 秒内）。
        (UserDefaults.standard.object(forKey: "cw.startDelayMs") as? Int) ?? 0
    }
    var onLog: ((String) -> Void)?
    var onFinished: ((String) -> Void)?
    var onStage: ((String) -> Void)?
    /// 0x4301 已被 iOS 接受，但一直没有控制连接。说明这一轮注定失败。
    /// 拆整轮会话是界面的职责（探针只能停自己），所以这里只上报，不自行 finish。
    var onControlWaitTimedOut: ((String) -> Void)?
    /// 一次会话最多等多久控制连接。
    /// 成功样本里 iOS 都在 0-1 秒内发起连接，所以等 8 秒就足够判断这一轮废了；
    /// 短一点的意义是：整条「换身份重来」的阶梯能在半分钟内走完，用户不用干等一分钟。
    var controlWait: TimeInterval = 8
    /// 第一次 0x4301 是否带 Wi-Fi 组；后面两次补发依次取反、再回到第一次的取值。
    /// 本机与 iPhone 本来就在同一网络，带组只是让 iOS 再「加入」一次，
    /// 里面写死的 WPA2 / 信道很可能与实际 AP 不符 —— 这是唯一可能让 iOS 静默放弃的字段。
    var firstSendIncludesWiFi = true

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool = true) {
        stop(); active = true; self.identity = identity; self.configuration = configuration
        self.expectsLocalControl = expectsLocalControl
        let run = generation
        transport.onData = { [weak self] data in self?.receive(data) }
        do {
            // Use transport type 2 for a Wi-Fi accessory connection.
            try transport.start(withIdentifier: configuration.deviceID, transportType: 2)
            stage(CWL("已创建本机配件端点（传输类型 2），正在建立 iAP2"))
            try transport.send(IAP2Packet.presence)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                do {
                    let syn = IAP2Packet(control: 0x80, sequence: self.sequence, acknowledgement: 0, session: 0,
                        payload: Data([1, 5, 8, 0, 7, 0xd0, 0, 0xfa, 3, 3, 1, 0, 1]))
                    try self.transport.send(syn.encoded())
                } catch { self.finish(CWL("本机传输写入失败：{1}", [String(describing: error.localizedDescription)])) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self, self.active, self.generation == run, !self.requested else { return }
                self.finish(CWL("会话启动超时（链路={1}，认证={2}，识别={3}）", [String(describing: self.linked), String(describing: self.authenticated), String(describing: self.identified)]))
            }
            // 成功的会话里 iOS 都在 0-1 秒内发起控制连接：controlWait 秒还没有 TCP 就说明这一轮废了，
            // 早一点交给界面换参数重来，比空等 45 秒有用。
            let controlWait = self.controlWait
            DispatchQueue.main.asyncAfter(deadline: .now() + controlWait) { [weak self] in
                guard let self, self.active, self.generation == run, self.expectsLocalControl, !self.controlConnected else { return }
                // 18:06 / 20:45 / 21:15 三次日志都是同一个结论：本机地址全程在线、Wi-Fi 组发与不发都一样，
                // iOS 连网卡都没碰过，却就是不拨号；关一次 Wi-Fi 或重启手机立刻就好。所以这不是凭据问题，
                // 而是 iOS 侧记住了「和这台接收端的上一次会话」。旧文案「请检查 Wi-Fi 名称和密码」把人
                // 引到错误方向，这里只报事实，重来的方式交给界面（换身份按阶梯自动走）。
                let text = CWL("iOS 未发起 CarPlay 控制连接（已等 {1} 秒）：不是 Wi-Fi 名称或密码的问题，本机地址全程在线。",
                    [String(describing: Int(controlWait))])
                if let onControlWaitTimedOut = self.onControlWaitTimedOut {
                    self.onLog?(text)
                    onControlWaitTimedOut(text)
                } else {
                    self.finish(text)
                }
            }
        } catch { finish(CWL("本机传输失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    func stop() {
        active = false; generation = UUID(); transport.stop(); transport.onData = nil; parser = IAP2Parser()
        identity = nil; configuration = nil; messageBytes = Data(); sequence = 0x10; acknowledgement = 0
        session = 1; lastPayloadSequence = nil; linked = false; authenticated = false; identified = false; requested = false; controlConnected = false
        bonjourReady = false; bonjourAt = nil; pendingStart = nil; resentAfterBonjour = false
        fallbackScheduled = false; delayScheduled = false
    }
    func didConnectControl() {
        guard active else { return }
        controlConnected = true
        stage(CWL("CarPlay 控制连接已建立，正在协商会话"))
    }
    private func requestSession(_ configuration: ReceiverConfiguration, includeWiFi: Bool) throws {
        // 调试开关：不发 Wi-Fi 组，用于验证 iOS 是否在尝试加入该网络时卡住。
        let omitWiFi = !includeWiFi || UserDefaults.standard.bool(forKey: "cw.noWiFiGroup")
        let wifi = omitWiFi ? nil : try AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
        // 调试开关：改用 127.0.0.1 告知地址，绕开「本机经 AP 回连自身」的限制。
        let useLoopback = UserDefaults.standard.bool(forKey: "cw.loopbackAddress")
        let address = useLoopback ? "127.0.0.1" : configuration.address
        onLog?(CWL("0x4301 内容：地址 {1}:{2}，设备 {3}，名称「{4}」，Wi-Fi 组 {5}，SSID「{6}」（{7} 字符），密码 {8} 字符，信道 {9}",
            [String(describing: address), String(describing: configuration.port),
             String(describing: configuration.deviceID), String(describing: configuration.name),
             String(describing: omitWiFi ? CWL("不发") : CWL("发送")),
             String(describing: configuration.ssid), String(configuration.ssid.utf8.count),
             String(configuration.password.utf8.count), String(describing: configuration.wifiChannel)]))
        try send(AccessoryMessages.startSession(address: address, port: configuration.port,
            deviceID: configuration.deviceID, wifi: wifi))
    }
    private func stage(_ message: String) { onLog?(message); onStage?(message) }
    private func finish(_ message: String) { onLog?(message); stop(); onFinished?(message) }
    private func ack() throws {
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement, session: 0).encoded())
    }
    private func send(_ message: IAP2Message) throws {
        sequence &+= 1
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement,
            session: session, payload: message.encoded()).encoded())
        onLog?(String(format: CWL("发送 iAP2 消息 0x%04X"), message.id))
    }
    private func receive(_ data: Data) {
        guard active else { return }
        do {
            for event in try parser.append(data) {
                switch event {
                case .presence: onLog?(CWL("本机 iOS 服务已响应 iAP2 在线探测"))
                case .packet(let packet):
                    acknowledgement = packet.sequence
                    if packet.control & 0x20 != 0 { throw ProtocolError.malformed(CWL("iOS 重置了 iAP2 链路")) }
                    if packet.control & 0x80 != 0 {
                        guard packet.payload.count >= 13 else { throw ProtocolError.malformed(CWL("iAP2 SYN 长度不足")) }
                        session = packet.payload[packet.payload.startIndex + 10]
                        linked = true; try ack(); stage(CWL("本机 iAP2 链路已连接，正在等待配件认证"))
                        continue
                    }
                    guard linked, packet.session == session, !packet.payload.isEmpty else { continue }
                    try ack()
                    if lastPayloadSequence == packet.sequence { continue }
                    lastPayloadSequence = packet.sequence
                    guard messageBytes.count + packet.payload.count <= 65535 else { throw ProtocolError.limitExceeded(CWL("iAP2 控制消息重组")) }
                    messageBytes.append(packet.payload)
                    while messageBytes.count >= 6 {
                        let count = Int(messageBytes[messageBytes.startIndex + 2]) * 256 + Int(messageBytes[messageBytes.startIndex + 3])
                        guard count >= 6 else { throw ProtocolError.malformed(CWL("控制消息长度")) }
                        guard messageBytes.count >= count else { break }
                        let message = try IAP2Message.parse(Data(messageBytes.prefix(count)))
                        messageBytes = Data(messageBytes.dropFirst(count))
                        try handle(message)
                        if !active { return }
                    }
                }
            }
        } catch { finish(CWL("本机配件会话失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    private func handle(_ message: IAP2Message) throws {
        guard let identity, let configuration else { return }
        onLog?(String(format: CWL("收到 iAP2 消息 0x%04X"), message.id))
        switch message.id {
        case 0xaa00:
            try send(IAP2Message(id: 0xaa01, parameters: [IAP2Parameter(id: 0, value: identity.certificateChain)]))
        case 0xaa02:
            guard let challenge = message.parameters.first(where: { $0.id == 0 })?.value else { throw ProtocolError.malformed(CWL("缺少认证挑战")) }
            try send(IAP2Message(id: 0xaa03, parameters: [IAP2Parameter(id: 0, value: identity.sign(challenge: challenge))]))
        case 0xaa04: finish(CWL("iOS 拒绝了配件认证（0xAA04）"))
        case 0xaa05: authenticated = true; stage(CWL("iOS 已接受配件认证"))
        case 0x1d00: try send(AccessoryMessages.identification(name: configuration.name, deviceID: configuration.deviceID))
        case 0x1d02: identified = true; stage(CWL("iOS 已接受配件识别，正在等待 CarPlay 可用通知"))
        case 0x1d03:
            let rejected = message.parameters.map { String(format: "%04X:%@", $0.id, $0.value.prefix(32).map { String(format: "%02X", $0) }.joined()) }.joined(separator: ",")
            finish(CWL("iOS 拒绝了配件识别（0x1D03）：{1}", [String(describing: rejected)]))
        case 0x4300:
            guard authenticated, identified else { throw ProtocolError.malformed(CWL("认证或识别完成前收到 CarPlay 可用通知")) }
            for group in message.parameters {
                let nested = try IAP2Parameter.parse(group.value)
                if let value = nested.first(where: { $0.id == 0 })?.value.first {
                    onLog?(CWL("CarPlay 可用传输 {1}：{2}", [String(describing: group.id), String(describing: value)]))
                }
            }
            // iOS 16 上控制连接可能先到（pair-verify 已通过），此处 controlConnected 已是 true，
            // 直接 return 会漏掉 requested=true，20 秒定时器会把已经全通的会话杀掉。
            if controlConnected || (!expectsLocalControl && requested) { requested = true; return }
            // 不再到点就回：先等 AirPlay 服务通告，再等满 startDelay，才回复 0x4301。
            pendingStart = configuration
            attemptStart(generation: generation)
        default: onLog?(String(format: CWL("未处理的配件消息 0x%04X"), message.id))
        }
    }
    /// Main thread, from the receiver: the _airplay._tcp record is on the wire now.
    func bonjourDidRegister() {
        if bonjourAt == nil { bonjourAt = ProcessInfo.processInfo.systemUptime }
        bonjourReady = true
        guard active, !controlConnected else { return }
        if pendingStart != nil { attemptStart(generation: generation); return }
        guard requested, !resentAfterBonjour, let configuration else { return }
        resentAfterBonjour = true
        onLog?(CWL("AirPlay 服务通告完成，补发一次 0x4301"))
        do { try requestSession(configuration, includeWiFi: firstSendIncludesWiFi) }
        catch { onLog?(CWL("补发 0x4301 失败：{1}", [String(describing: error)])) }
    }
    /// 回复 0x4301 的唯一入口：等通告 => 等满 startDelay => 发。
    private func attemptStart(generation run: UUID) {
        guard active, generation == run, !controlConnected, let pending = pendingStart else { return }
        guard bonjourReady, let registeredAt = bonjourAt else {
            onLog?(CWL("CarPlay 已可用，但 AirPlay 服务通告尚未完成，暂缓发送 0x4301"))
            scheduleFallback(generation: run)
            return
        }
        let wait = registeredAt + startDelay - ProcessInfo.processInfo.systemUptime
        if wait > 0.05 {
            guard !delayScheduled else { return }
            delayScheduled = true
            onLog?(CWL("等 AirPlay 通告满 {1} 毫秒后再回复 0x4301（还需 {2} 毫秒）",
                [String(Int(startDelay * 1000)), String(Int(wait * 1000))]))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self else { return }
                self.delayScheduled = false
                self.attemptStart(generation: run)
            }
            return
        }
        beginStart(pending)
    }
    /// 通告迟迟不来（服务注册失败等）时不能一直不发，1.5 秒后按原样回复一次。
    private func scheduleFallback(generation run: UUID) {
        guard !fallbackScheduled else { return }
        fallbackScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.active, self.generation == run, !self.controlConnected else { return }
            if !self.bonjourReady {
                self.onLog?(CWL("等待 AirPlay 通告超时，按原样回复 0x4301"))
                self.bonjourAt = ProcessInfo.processInfo.systemUptime - self.startDelay
                self.bonjourReady = true
            }
            self.attemptStart(generation: run)
        }
    }
    private func beginStart(_ configuration: ReceiverConfiguration) {
        pendingStart = nil
        do { try requestSession(configuration, includeWiFi: firstSendIncludesWiFi) }
        catch { finish(CWL("会话请求失败：{1}", [String(describing: error)])); return }
        if !requested && expectsLocalControl {
            let run = generation
            // 只补发一次，而且换一种 Wi-Fi 组策略：成功的会话里 iOS 都在 0-1 秒内就连，
            // 重复发同样的 0x4301 不会改变 iOS 的决定，反而可能让它的状态机重新开始计时。
            // 哪一次生效，日志里的「Wi-Fi 组 发送 / 不发」能直接看出来。
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.active, self.generation == run, !self.controlConnected else { return }
                do { try self.requestSession(configuration, includeWiFi: !self.firstSendIncludesWiFi) }
                catch { self.finish(CWL("会话重试失败：{1}", [String(describing: error)])) }
            }
            // 决定性诊断：iOS 只在「准备加入某个 Wi-Fi」时才会动网卡。等连接期间采样本机地址，
            // 地址消失/变化 ⇒ iOS 正在重新关联 Wi-Fi（问题在入网参数）；始终不变 ⇒ iOS 连网卡都没碰，
            // 拒绝发生在 CarPlay 会话管理层，与 SSID/信道/密码无关。
            let lateSample = max(4.0, self.controlWait - 1.5)
            for delay in [3.0, lateSample] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.active, self.generation == run, !self.controlConnected else { return }
                    let addresses = ReceiverConfiguration.localIPv4Addresses()
                    self.onLog?(CWL("已等 {1} 秒仍无控制连接：本机地址 {2}（无变化即说明 iOS 未改动 Wi-Fi）",
                        [String(format: "%.1f", delay), addresses.isEmpty ? CWL("（已无地址）") : addresses.joined(separator: "、")]))
                }
            }
        }
        requested = true
        stage(expectsLocalControl
            ? CWL("已请求在 {1}:{2} 启动 CarPlay，会话正在等待 TCP 连接", [String(describing: configuration.address), String(describing: configuration.port)])
            : CWL("已向 {1}（{2}:{3}）请求 CarPlay。请保持此 App 运行并查看 iPad 画面。", [String(describing: configuration.name), String(describing: configuration.address), String(describing: configuration.port)]))
    }
}
