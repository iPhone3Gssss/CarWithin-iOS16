import Foundation
import Network
import CoreGraphics

/// All listener/session state is confined to queue. UI callbacks are always main-thread.
final class NativeReceiver {
    private let queue = DispatchQueue(label: "TDSCarKit.receiver")
    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private var sessions: [UUID: SessionState] = [:]
    /// Access units handed to the main thread but not yet consumed. Over the limit, the local
    /// display skips to the next keyframe instead of dropping arbitrary (dependent) P-frames.
    private var localInFlight = 0
    private var localSkipping = false
    private let maximumLocalInFlight = 12
    private var localVideoEnabled = true
    /// 控制连接在 pair-verify 通过、但 auth-setup 之前被 iPhone 正常关掉时上报。
    /// 10:36 实测：这一轮只要出现「先拒一次 verify 逼它重新配对」，重新配对后 iPhone
    /// 会在 M4 之后直接 FIN，永远不发 auth-setup；只有 iPhone 自己主动发起 pair-setup
    /// （也就是它根本没有这台接收端的配对记录）才走得下去。所以上层收到这个回调要做的
    /// 不是重发 0x4301，而是换掉 AirPlay 接收端身份（pi/pk），让 iPhone 手上一份记录都没有。
    var onVerifiedNoAuth: (() -> Void)?

    // MARK: 控制面静默看门狗
    //
    // iPhone 静默断流时 TCP 不会立刻报错（要等系统 keepalive，可能几分钟），画面就冻在最后一帧，
    // 用户只能靠刷新浏览器「碰」回来；而 RTSP 队列一旦被堵住，连日志也会一起停，看起来像什么都没发生。
    // 看门狗跑在自己的队列上，并且每 3 秒往 RTSP 队列丢一个探针，因此下面两种情况都能被写进日志：
    //   · 探针还在跑、控制面没数据 → iPhone 不发（真静默断流）
    //   · 探针也跑不动           → 我们自己的 RTSP 队列被卡死
    private let watchdogQueue = DispatchQueue(label: "TDSCarKit.control-watchdog")
    private var watchdog: DispatchSourceTimer?
    private let watchdogLock = NSLock()
    private var lastControlMicros: UInt64 = 0
    private var queueAliveMicros: UInt64 = 0
    private var watchdogActive = false
    /// 当前活动的控制连接数（由 RTSP 队列增减、由看门狗线程读取）。
    private var controlCount = 0
    private var silenceWarned = false
    private var silenceRestartAsked = false
    private var queueBlockedWarnedAt: UInt64 = 0

    func setLocalVideoEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            self?.localVideoEnabled = enabled
            if !enabled { self?.localSkipping = false }
        }
    }
    #if DEBUG
    private var diagnosticStarted = ProcessInfo.processInfo.systemUptime
    private var diagnosticCPU = TailingPerformanceDiagnostics.cpuTime()
    private var diagnosticFrames = 0, diagnosticBytes = 0
    private var diagnosticPreviousArrival: Double?
    private var diagnosticGap = 0.0, diagnosticWork = 0.0, diagnosticMainDelay = 0.0, diagnosticMainWork = 0.0
    private func recordPerformance(arrival: Double, bytes: Int, work: Double) {
        diagnosticFrames += 1; diagnosticBytes += bytes
        if let previous = diagnosticPreviousArrival { diagnosticGap = max(diagnosticGap, arrival - previous) }
        diagnosticPreviousArrival = arrival; diagnosticWork = max(diagnosticWork, work)
        let elapsed = arrival - diagnosticStarted
        guard elapsed >= 5 else { return }
        let cpu = TailingPerformanceDiagnostics.cpuTime()
        log(String(format: CWL("接收性能：输入 %.1f FPS / %.0f KiB/s，最大帧间隔 %.0f ms，转发最大 %.1f ms，本机队列 %d，主线程排队/处理最大 %.1f/%.1f ms，CPU %.0f%%（单核100%%），热状态 %d，低电量模式 %d"),
            Double(diagnosticFrames) / elapsed, Double(diagnosticBytes) / elapsed / 1024,
            diagnosticGap * 1000, diagnosticWork * 1000, localInFlight,
            diagnosticMainDelay * 1000, diagnosticMainWork * 1000,
            (cpu - diagnosticCPU) / elapsed * 100, ProcessInfo.processInfo.thermalState.rawValue,
            ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0))
        diagnosticStarted = arrival; diagnosticCPU = cpu; diagnosticFrames = 0; diagnosticBytes = 0
        diagnosticGap = 0; diagnosticWork = 0; diagnosticMainDelay = 0; diagnosticMainWork = 0
    }
    #endif
    // forceKeyFrame state: throttled sends, resent every second until a keyframe arrives.
    private var keyframeWantedSince: DispatchTime?
    private var keyframeLastSent: DispatchTime?
    private var keyframeAttempts = 0
    private var keyframeReason = ""
    private var touchSlots = TouchSlots(count: CarPlayInfo.touchContacts)
    private var displaySize: (width: Int, height: Int)?
    // 画面进度：原来 CarPlayMediaSession 只打印前 2 个访问单元，远程看日志无法判断到底有没有出画。
    // 这里按访问单元累计，满 300 个或距上一条满 8 秒就记一次（静止画面帧率低，只按帧数会一直不打印），
    // 同时让 /viewers 能随时读到实时值。
    private let videoStatsLock = NSLock()
    private var videoUnits = 0
    private var videoBytes = 0
    private var videoFirstUnitAt: Date?
    private var lastVideoProgressAt: Date?
    private var loggedVideoUnits = 0
    private var nightMode: Bool?
    private var generation = UUID()
    private var airPlayIdentity: AirPlayCredentials?
    private let videoOutput = VideoOutputServer()
    private let carLife = CarLifeOutput()
    private let zeeho = ZeehoOutput()
    private let zeeho62 = Zeeho62Legacy.ZeehoOutput()
    var onZeehoState: ((String) -> Void)?
    private let ninebot = NinebotOutput()
    var onNinebotState: ((String) -> Void)?
    private let cfmoto5 = CfmotoOutput(name: "cfmoto5")
    private let cfmoto62 = CfmotoOutput(name: "cfmoto62")
    var onCfmotoState: ((String) -> Void)?
    private let tailing = TailingOutput()
    var onTailingState: ((String) -> Void)?
    private lazy var carLink = CarLinkRelay(queue: queue)
    var onCarLifeState: ((String) -> Void)?
    var onCarLinkState: ((String) -> Void)?
    /// Main thread: the primary browser's screen changed.
    var onBrowserDisplay: ((BrowserDisplay?, UUID?) -> Void)?
    /// Main thread: a browser keeps hitching.
    var onBrowserStruggling: ((String, String) -> Void)?
    /// Main thread: the CarPlay car button was tapped (requestUI).
    var onCarUIRequested: (() -> Void)?
    // NetService must be published/stopped on a thread with a run loop (main).
    private var discoveryService: NetService?
    var onLog: ((String) -> Void)?
    var onListening: ((UInt16) -> Void)?
    var onControlConnected: (() -> Void)?
    /// Main thread: 控制连接在验证通过后长时间收不到 SETUP，需要重新走一次 0x4301。
    var onControlStalled: (() -> Void)?
    /// Main thread: iPhone 用 TEARDOWN 拆掉了整个媒体会话（不是某一路流）。
    var onSessionTornDown: (() -> Void)?
    /// Main thread: 会话已建立（SETUP 都过了）之后，控制面连续 25 秒没有任何请求。
    /// 典型场景是 Wi-Fi 抖动后 iOS 静默丢掉会话：TCP 不报错，画面永远冻在最后一帧。
    var onControlSilent: (() -> Void)?
    /// Main thread: the _airplay._tcp mDNS record has been advertised. iOS resolves the
    /// control port from this record when it handles 0x4301, so the accessory must not
    /// answer 0x4301 before this fires.
    var onAirPlayServiceRegistered: (() -> Void)?
    var onVideo: ((Data, VideoCodec) -> Void)?
    var onAirPlayReady: ((UUID) -> Void)?
    var onVideoOutputState: ((String) -> Void)?
    var onFailure: (() -> Void)?

    /// BMS updates are serialized with output startup; CoreGraphics images are
    /// immutable and reused by the instrument encoder until the next update.
    func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
        queue.async { [weak self] in self?.ninebot.setBMSOverlay(image, configuration: configuration) }
    }

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, advertise: Bool = true,
               preferredViewer: UUID? = nil) {
        let listening = onListening
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            self.videoOutput.onLog = { [weak self] in self?.log($0) }
            // /viewers 第一行显示本机画面进度：浏览器没连时也能判断到底有没有出画。
            self.videoOutput.videoProgress = { [weak self] in self?.videoProgress ?? "" }
            self.videoOutput.onAirPlayReady = { [weak self] id in
                DispatchQueue.main.async { [weak self] in self?.onAirPlayReady?(id) }
            }
            self.videoOutput.onState = { [weak self] in self?.onVideoOutputState?($0) }
            self.videoOutput.onKeyframeRequest = { [weak self] in self?.requestKeyFrame(reason: $0) }
            self.displaySize = (configuration.width, configuration.height)
            self.videoOutput.onTouches = { [weak self] source, points in self?.touches(source: source, points) }
            self.videoOutput.onControl = { [weak self] in self?.press($0) }
            self.videoOutput.onDisplay = { [weak self] display, viewerID in
                DispatchQueue.main.async { self?.onBrowserDisplay?(display, viewerID) }
            }
            self.videoOutput.onStruggling = { [weak self] peer, reason in DispatchQueue.main.async { self?.onBrowserStruggling?(peer, reason) } }
            if let target = configuration.zeehoAddress {
                let phone = configuration.tailingPhoneInfo ?? TailingPhoneInfo(package: Bundle.main.bundleIdentifier ?? "CarWithin",
                    versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
                    model: "iPhone", systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                    width: configuration.width, height: configuration.height, rotation: 1)
                if configuration.zeehoProfile == .zeeho62 {
                    let legacyPhone = Zeeho62Legacy.TailingPhoneInfo(package: phone.package, versionCode: phone.versionCode,
                        model: phone.model, systemVersion: phone.systemVersion, width: phone.width, height: phone.height, rotation: phone.rotation)
                    self.zeeho62.start(localAddress: configuration.address,
                        targetAddress: configuration.zeehoAutomaticAddress ? "" : target, phone: legacyPhone,
                        onState: { [weak self] in self?.onZeehoState?($0) },
                        onLog: { [weak self] in self?.log($0) },
                        requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: "极核 6.2 寸解码恢复") })
                } else {
                    self.zeeho.start(localAddress: configuration.address,
                        targetAddress: configuration.zeehoAutomaticAddress ? "" : target,
                        profile: configuration.zeehoProfile, frameRate: configuration.zeehoFrameRate,
                        videoMode: configuration.zeehoVideoMode,
                        sourceSize: InstrumentFrameSize(width: configuration.width, height: configuration.height), phone: phone,
                        onState: { [weak self] in self?.onZeehoState?($0) },
                        onLog: { [weak self] in self?.log($0) },
                        requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: CWL("极核解码恢复")) })
                }
            }
            if let profile = configuration.cfmotoProfile,
               let target = configuration.cfmotoAddress.flatMap({ $0.isEmpty ? nil : $0 })
                   ?? PxcConnection.gateway(for: configuration.address) {
                let output = profile == .sixInch ? self.cfmoto62 : self.cfmoto5
                let phone = configuration.tailingPhoneInfo ?? TailingPhoneInfo(package: Bundle.main.bundleIdentifier ?? "CarWithin",
                    versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
                    model: "iPhone", systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                    width: configuration.width, height: configuration.height, rotation: 1)
                output.start(localAddress: configuration.address, targetAddress: target, phone: phone, profile: profile,
                             onState: { [weak self] in self?.onCfmotoState?($0) },
                             onLog: { [weak self] in self?.log($0) },
                             requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: "春风解码恢复") })
            }
            if let target = configuration.ninebotAddress {
                self.ninebot.start(localAddress: configuration.address, targetAddress: target, mode: configuration.ninebotMode,
                    onState: { [weak self] in self?.onNinebotState?($0) },
                    onLog: { [weak self] in self?.log($0) },
                    requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: CWL("九号解码恢复")) })
            }
            if let target = configuration.tailingAddress {
                self.tailing.onLog = { [weak self] in self?.log($0) }
                self.tailing.onState = { [weak self] in self?.onTailingState?($0) }
                self.tailing.onKeyframeRequest = { [weak self] in self?.requestKeyFrame(reason: CWL("台铃解码恢复")) }
                let phone = configuration.tailingPhoneInfo ?? TailingPhoneInfo(package: Bundle.main.bundleIdentifier ?? "CarWithin",
                    versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
                    model: "iPhone", systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                    width: configuration.width, height: configuration.height, rotation: 1)
                self.tailing.start(localAddress: configuration.address, targetAddress: target, phone: phone)
            }
            if configuration.carLifeEnabled {
                self.carLife.onLog = { [weak self] in self?.log($0) }
                self.carLife.onState = { [weak self] in self?.onCarLifeState?($0) }
                self.carLife.onTouches = { [weak self] in self?.touches(source: "carlife", $0) }
                self.carLife.onControl = { [weak self] in self?.press($0) }
                self.carLife.onKeyframeRequest = { [weak self] in self?.requestKeyFrame(reason: $0) }
                self.carLife.start(targetAddress: configuration.carLifeAddress, width: configuration.width,
                                   height: configuration.height, fps: configuration.maxFPS)
            }
            if let address = configuration.carLinkRelayAddress {
                self.carLink.onState = { [weak self] status in
                    self?.log(status)
                    DispatchQueue.main.async { [weak self] in self?.onCarLinkState?(status) }
                }
                self.carLink.onTouches = { [weak self] in self?.touches(source: "carlink-relay", $0) }
                self.carLink.onControl = { [weak self] in self?.press($0) }
                self.carLink.onKeyframe = { [weak self] in self?.requestKeyFrame(reason: CWL("CarLink 中继")) }
                self.carLink.start(host: address, port: ReceiverConfiguration.carLinkRelayPort, fps: configuration.maxFPS)
            }
            if let port = configuration.videoOutputPort {
                self.videoOutput.start(port: port, securePort: configuration.secureVideoOutputPort,
                                       width: configuration.width, height: configuration.height, fps: configuration.maxFPS,
                                       performance: configuration.browserPerformance, showTouches: configuration.showTouches,
                                       preferredViewer: preferredViewer, browserAudio: configuration.browserAudio,
                                       airPlayStreamID: configuration.airPlayStreamID, airPlayAddress: configuration.address)
            }
            do { self.airPlayIdentity = advertise ? try AirPlayCredentials() : nil }
            catch { self.fail(CWL("AirPlay 身份创建失败：{1}", [String(describing: error.localizedDescription)])); return }
            if configuration.audioEnabled {
                do {
                    for bits: UInt64 in [0x10000000, 0x20000000, 0x40000000] {
                        let format = try ReceiverAudioFormat(bits: bits)
                        _ = try NativeAudioDecoder(format: format)
                        _ = try NativeOpusEncoder(rate: format.sampleRate)
                    }
                    self.log(CWL("原生 Opus 语音编解码器可用（16/24/48 kHz）"))
                } catch { self.fail(CWL("无线音频编解码器不可用：{1}", [String(describing: error.localizedDescription)])); return }
            }
            self.log(CWL("请求 {1}×{2} @ {3} FPS，{4}；音频{5}", [String(describing: configuration.width), String(describing: configuration.height), String(describing: configuration.maxFPS), String(describing: configuration.videoCodec.displayName), String(describing: configuration.audioEnabled ? CWL("已启用（PCM/AAC/Opus）") : CWL("已关闭"))]))
            self.listen(configuration: configuration, identity: identity, port: configuration.port, onReady: listening)
        }
    }
    private func listen(configuration: ReceiverConfiguration, identity: AccessoryIdentity, port: UInt16?, onReady: ((UInt16) -> Void)?) {
        let generation = self.generation
        do {
            let candidate = try NWListener(using: .tcp, on: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
            let features = CarPlayInfo.features(audio: configuration.audioEnabled)
            log(CWL("CarPlay 能力位 0x{1}（iOS 16 补丁版，第 26 位=0x4000000 已保留）", [String(format: "%llx", features)]))
            if let airPlayIdentity {
                // pi 是 iOS 记住「上一台接收端」的身份，跨会话比对这一行就能看出身份有没有换。
                log(CWL("AirPlay 接收端身份 pi={1}…，配件标识 {2}",
                    [String(airPlayIdentity.identifier.prefix(8)), String(describing: configuration.deviceID)]))
                let txt: [String: String] = ["deviceid": configuration.deviceID,
                    "features": String(format: "0x%x,0x%x", UInt32(truncatingIfNeeded: features), UInt32(truncatingIfNeeded: features >> 32)),
                    "flags": "0x4", "model": "TDSCarKit1,1", "srcvers": "509.11", "protovers": "1.1",
                    "pi": airPlayIdentity.identifier, "pk": airPlayIdentity.signingKey.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()]
                candidate.service = NWListener.Service(name: configuration.name, type: "_airplay._tcp", txtRecord: NWTXTRecord(txt))
                candidate.serviceRegistrationUpdateHandler = { [weak self] change in
                    let text = String(describing: change)
                    self?.log(CWL("Bonjour 注册状态：{1}", [text]))
                    // Only the "add" state means the record is actually on the wire.
                    guard text.lowercased().hasPrefix("add") else { return }
                    DispatchQueue.main.async { [weak self] in self?.onAirPlayServiceRegistered?() }
                }
            }
            listener = candidate
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let self, let candidate, self.generation == generation, self.listener === candidate else { return }
                switch state {
                case .ready:
                    guard let actualPort = candidate.port?.rawValue else { self.fail(CWL("监听器未获得端口")); return }
                    self.log(CWL("原生 RTSP 监听器已在端口 {1} 就绪", [String(describing: actualPort)]))
                    self.startWatchdog()
                    let advertiseDiscovery = self.airPlayIdentity != nil
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        if advertiseDiscovery {
                            let service = NetService(domain: "local.", type: ReceiverConfiguration.discoveryType,
                                name: configuration.name, port: Int32(actualPort))
                            service.setTXTRecord(NetService.data(fromTXTRecord: [
                                "app": Data("TDSCarKit".utf8), "deviceid": Data(configuration.deviceID.utf8)]))
                            self.discoveryService?.stop(); self.discoveryService = service; service.publish()
                            self.onLog?(CWL("正在通过 {1} 发布 {2}", [String(describing: ReceiverConfiguration.discoveryType), String(describing: configuration.name)]))
                        }
                        onReady?(actualPort)
                    }
                case .failed(let error):
                    if port != nil, case .posix(.EADDRINUSE) = error {
                        self.log(CWL("端口 {1} 已被占用，正在申请可用端口", [String(describing: port!)]))
                        candidate.cancel(); self.listener = nil
                        self.listen(configuration: configuration, identity: identity, port: nil, onReady: onReady)
                    } else { self.fail(CWL("监听器失败：{1}", [String(describing: error.localizedDescription)])) }
                default: break
                }
            }
            candidate.newConnectionHandler = { [weak self, weak candidate] connection in
                guard let self, self.generation == generation, self.listener === candidate,
                      self.connections.count < 8 else { connection.cancel(); return }
                let id = UUID(); self.connections[id] = connection
                let state = SessionState(credentials: self.airPlayIdentity)
                self.sessions[id] = state
                if case .hostPort(let host, _) = connection.endpoint { state.peerAddress = "\(host)" }
                connection.stateUpdateHandler = { [weak self, weak connection] update in
                    guard let self, let connection else { return }
                    switch update {
                    case .ready:
                        self.log(CWL("收到控制连接（来自 {1}）", [state.peerAddress.isEmpty ? CWL("未知地址") : state.peerAddress]))
                        state.countedInWatchdog = true
                        self.markControlOpened()
                        RTSPTrace.shared.beginSession(state.peerAddress.isEmpty ? "未知来源" : state.peerAddress)
                        DispatchQueue.main.async { [weak self] in self?.onControlConnected?() }
                        self.armIdleCheck(connection, id: id, state: state)
                        self.receive(connection, id: id, state: state, configuration: configuration, identity: identity)
                    case .failed(let error):
                        self.log(CWL("控制连接失败：{1}；{2}", [String(describing: error.localizedDescription), state.summary]))
                        self.releaseControl(state)
                        state.media?.stop(); self.sessions.removeValue(forKey: id); self.connections.removeValue(forKey: id)
                    case .cancelled:
                        self.log(CWL("控制连接已取消；{1}", [state.summary]))
                        self.releaseControl(state)
                        state.media?.stop(); self.sessions.removeValue(forKey: id); self.connections.removeValue(forKey: id)
                    default: break
                    }
                }
                connection.start(queue: self.queue)
            }
            candidate.start(queue: queue)
        } catch let error as NWError {
            if port != nil, case .posix(.EADDRINUSE) = error {
                log(CWL("端口 {1} 已被占用，正在申请可用端口", [String(describing: port!)]))
                listen(configuration: configuration, identity: identity, port: nil, onReady: onReady)
            } else { fail(CWL("无法创建监听器：{1}", [String(describing: error.localizedDescription)])) }
        } catch { fail(CWL("无法创建监听器：{1}", [String(describing: error)])) }
    }
    private func fail(_ message: String) {
        log(message); stopOnQueue()
        DispatchQueue.main.async { [weak self] in self?.onFailure?() }
    }
    func stop() { queue.async { [weak self] in self?.stopOnQueue() } }
    private var activeMedia: CarPlayMediaSession? { sessions.values.first(where: { $0.media != nil })?.media }
    /// All fingers currently held by `source` (normalized 0…1); an empty list releases them.
    func touches(source: String, _ points: [TouchPoint]) {
        queue.async { [weak self] in
            guard let self, let size = self.displaySize else { return }
            let report = self.touchSlots.update(source: source, points: points)
            guard !report.isEmpty else { return }
            let contacts = report.map { entry in
                CarPlayInfo.TouchContact(slot: entry.slot,
                    x: UInt16(clamping: Int((min(max(entry.x, 0), 1) * Double(max(size.width - 1, 0))).rounded())),
                    y: UInt16(clamping: Int((min(max(entry.y, 0), 1) * Double(max(size.height - 1, 0))).rounded())),
                    down: entry.down)
            }
            self.activeMedia?.touch(contacts)
        }
    }
    func press(_ control: CarPlayControl) {
        queue.async { [weak self] in
            guard let self, let media = self.activeMedia else { self?.log(CWL("CarPlay 尚未连接，无法发送「{1}」", [String(describing: control.title)])); return }
            let knobUp = CarPlayInfo.knobReport()
            switch control {
            case .home: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(home: true), release: knobUp)
            case .back: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(back: true), release: knobUp)
            case .select: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(select: true), release: knobUp)
            case .knobPrevious: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: -1), release: knobUp)
            case .knobNext: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: 1), release: knobUp)
            case .previous: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.previous.rawValue]), release: Data([0]))
            case .playPause: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.playPause.rawValue]), release: Data([0]))
            case .next: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.next.rawValue]), release: Data([0]))
            case .siri: media.requestSiri()
            case .hookSwitch: media.pressHID(CarPlayInfo.HID.telephony, Data([CarPlayInfo.TelephonyKey.hookSwitch.rawValue]), release: Data([0]))
            }
        }
    }
    /// Day/night appearance for CarPlay. Remembered across sessions and sent once the event channel is up.
    func setNightMode(_ night: Bool) {
        queue.async { [weak self] in
            guard let self, self.nightMode != night else { return }
            self.nightMode = night
            self.sessions.values.forEach { $0.media?.setNightMode(night) }
        }
    }
    /// Thread-safe entry for decoders (local display, browser viewers) that need a fresh keyframe.
    func requestKeyFrame(reason: String) {
        queue.async { [weak self] in self?.requestKeyFrameOnQueue(reason: reason) }
    }
    private func requestKeyFrameOnQueue(reason: String) {
        let now = DispatchTime.now()
        if keyframeWantedSince == nil { keyframeWantedSince = now; keyframeAttempts = 0; keyframeReason = reason }
        // 250 ms throttle: several viewers recovering together share one request.
        if let last = keyframeLastSent, now.uptimeNanoseconds - last.uptimeNanoseconds < 250_000_000 { return }
        sendKeyFrameRequest()
    }
    private func sendKeyFrameRequest() {
        guard keyframeWantedSince != nil else { return }
        guard let media = sessions.values.first(where: { $0.media?.hasEventChannel == true })?.media else { return }
        // iPhone 还没协商 110 画面流时不要发关键帧请求：换回的 408 会打乱事件通道，
        // 而且这时候本来就没有解码器在等帧，等画面流建立后自然会有关键帧。
        guard media.readyForVideo else { return }
        keyframeAttempts += 1
        keyframeLastSent = .now()
        guard media.requestKeyFrame() else { return }
        if keyframeAttempts == 1 { log(CWL("已请求关键帧（{1}）", [String(describing: keyframeReason)])) }
        guard keyframeAttempts < 8 else {
            log(CWL("iPhone 未响应关键帧请求（已重试 {1} 次），等待自然关键帧", [String(describing: keyframeAttempts)]))
            keyframeWantedSince = nil; return
        }
        let run = generation
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.generation == run, self.keyframeWantedSince != nil else { return }
            self.sendKeyFrameRequest()
        }
    }
    private func keyframeArrived() {
        guard let since = keyframeWantedSince else { return }
        keyframeWantedSince = nil
        let ms = (DispatchTime.now().uptimeNanoseconds - since.uptimeNanoseconds) / 1_000_000
        log(CWL("关键帧已到达（{1} ms，{2} 次请求）", [String(describing: ms), String(describing: keyframeAttempts)]))
    }
    private static func containsRandomAccess(_ accessUnit: Data, codec: VideoCodec) -> Bool {
        (try? AnnexB.units(in: accessUnit))?.contains { codec.isRandomAccess($0) } ?? false
    }
    private func stopOnQueue() {
        stopWatchdog()
        DispatchQueue.main.async { [weak self] in self?.discoveryService?.stop(); self?.discoveryService = nil }
        generation = UUID(); listener?.cancel(); listener = nil
        videoOutput.stop()
        carLife.stop()
        zeeho.stop()
        zeeho62.stop()
        ninebot.stop()
        cfmoto5.stop()
        cfmoto62.stop()
        tailing.stop()
        carLink.stop()
        #if DEBUG
        diagnosticStarted = ProcessInfo.processInfo.systemUptime
        diagnosticCPU = TailingPerformanceDiagnostics.cpuTime()
        diagnosticFrames = 0; diagnosticBytes = 0; diagnosticPreviousArrival = nil
        diagnosticGap = 0; diagnosticWork = 0; diagnosticMainDelay = 0; diagnosticMainWork = 0
        #endif
        localSkipping = false; keyframeWantedSince = nil; keyframeLastSent = nil; keyframeAttempts = 0
        touchSlots.reset()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        sessions.values.forEach { $0.media?.stop() }; sessions.removeAll()
    }
    private final class SessionState {
        var parser = RTSPParser()
        var authenticated = false
        var setup: PairSetup?
        var verify: PairVerify?
        var cipher: ControlCipher?
        var media: CarPlayMediaSession?
        var peerAddress = ""
        /// 这条连接是否已经计入看门狗的活动连接数（避免 .failed + .cancelled 重复扣减）。
        var countedInWatchdog = false
        // 诊断用：iPhone 到底发了多少字节、我们回了多少、停在哪个阶段一目了然。
        var bytesIn = 0
        var bytesOut = 0
        var requestCount = 0
        var lastRequest = "-"
        var lastActivity = Date()
        var openedAt = Date()
        var idleToken = 0
        var stallReported = false
        var teardownReported = false
        var didSetup = false
        var closedLogged = false
        var stageText: String {
            if media != nil { return CWL("已 SETUP") }
            if authenticated { return CWL("已认证未 SETUP") }
            if cipher != nil { return CWL("已验证未认证") }
            return CWL("未配对")
        }
        var summary: String {
            CWL("收 {1} 字节 / 发 {2} 字节 / 请求 {3} 次 / 阶段 {4} / 最后 {5} / 持续 {6} 秒",
                [String(bytesIn), String(bytesOut), String(requestCount), stageText, lastRequest,
                 String(Int(Date().timeIntervalSince(openedAt)))])
        }
        init(credentials: AirPlayCredentials?) {
            if let credentials {
                setup = PairSetup(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try credentials.saveController($0, key: $1)
                }
                verify = PairVerify(identifier: credentials.identifier, signingKey: credentials.signingKey) { id in
                    // 只在本机确实没有这个控制端的记录时才回「不认识」，让 iPhone 自己改走 pair-setup。
                    // 以前这里有一层「每次启动先假装不认识一次」，10:36 实测证明它会把整个会话毒掉：
                    // 拒一次 → iPhone 重新配对 → 再 verify 通过 → 然后直接 FIN，连 auth-setup 都不发。
                    try? credentials.controller(id)
                }
            }
        }
    }
    private func receive(_ connection: NWConnection, id: UUID, state: SessionState,
                         configuration: ReceiverConfiguration, identity: AccessoryIdentity) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self, self.connections[id] != nil else { return }
            do {
                if let data, !data.isEmpty {
                    state.bytesIn += data.count
                    state.lastActivity = Date()
                    self.markControlActivity()
                    self.log(CWL("控制通道 ← {1} 字节（{2}，累计 {3}）",
                        [String(data.count), state.cipher == nil ? CWL("明文") : CWL("密文"), String(state.bytesIn)]))
                    self.armIdleCheck(connection, id: id, state: state)
                    var input = data
                    while true {
                        let plaintext = try state.cipher?.receive(input) ?? input
                        guard let request = try state.parser.append(plaintext, maximumRequests: 1).first else { break }
                        state.requestCount += 1
                        state.lastRequest = "\(request.method) \(request.target.components(separatedBy: "?")[0])"
                        self.log(CWL("{1} {2} [{3} 字节]", [String(describing: request.method), String(describing: request.target.prefix(100)), String(describing: request.body.count)]))
                        let response = try self.respond(request, state: state, configuration: configuration, identity: identity)
                        RTSPTrace.shared.record(request: request, response: response)
                        let encoded = response.encoded(for: request)
                        let wire = try state.cipher?.encrypt(encoded) ?? encoded
                        state.bytesOut += wire.count
                        connection.send(content: wire, completion: .contentProcessed { [weak self] error in
                            if let error { self?.log(CWL("控制通道写入失败：{1}", [String(describing: error.localizedDescription)])); connection.cancel() }
                        })
                        input = Data()
                        if state.cipher == nil, let keys = state.verify?.keys {
                            // M4 is plaintext. Only subsequent bytes use the negotiated record keys.
                            state.cipher = ControlCipher(readKey: keys.read, writeKey: keys.write)
                            input = state.parser.takeBufferedData()
                            self.log(CWL("Pair-Verify 已通过，已启用加密控制（已在解析器中缓存 {1} 字节）", [String(input.count)]))
                        }
                    }
                }
                if complete || error != nil {
                    if !state.closedLogged {
                        state.closedLogged = true
                        let reason = error.map { String(describing: $0.localizedDescription) } ?? CWL("对端正常关闭")
                        self.log(CWL("控制连接结束：{1}；{2}", [reason, state.summary]))
                    }
                    let premature = !state.didSetup && state.requestCount > 0 && !state.stallReported
                    connection.cancel(); self.sessions.removeValue(forKey: id); self.connections.removeValue(forKey: id)
                    if premature {
                        state.stallReported = true
                        // 加密通道已经通了（pair-verify 过）、却在 auth-setup 之前被正常关闭：
                        // 这不是参数问题，是 iPhone 对这台接收端的配对状态有意见。重发 0x4301 只会
                        // 重复同一个死循环（10:36 连了 4 轮都一样），必须换 pi/pk 让它手上没有记录。
                        let verifiedNoAuth = state.cipher != nil && !state.authenticated
                        self.log(verifiedNoAuth
                            ? CWL("会话在 pair-verify 之后、auth-setup 之前被 iPhone 关掉：这一轮已经废了，准备换接收端身份重来")
                            : CWL("会话在 SETUP 之前就被 iPhone 关掉了，准备自动重连"))
                        DispatchQueue.main.async { [weak self] in
                            guard let self else { return }
                            if verifiedNoAuth { self.onVerifiedNoAuth?() } else { self.onControlStalled?() }
                        }
                    }
                } else { self.receive(connection, id: id, state: state, configuration: configuration, identity: identity) }
            } catch {
                self.log(CWL("控制连接被拒绝：{1}；{2}", [String(describing: error), state.summary]))
                connection.cancel(); self.sessions.removeValue(forKey: id); self.connections.removeValue(forKey: id)
            }
        }
    }
    /// 每 3 秒检查一次空闲：iPhone 到底是不再发，还是我们把回应卡住了，靠这条日志区分。
    private func armIdleCheck(_ connection: NWConnection, id: UUID, state: SessionState) {
        state.idleToken += 1
        let token = state.idleToken
        let stamp = state.lastActivity
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.connections[id] != nil, state.idleToken == token else { return }
            guard state.lastActivity == stamp else { return }
            let idle = Int(Date().timeIntervalSince(stamp))
            self.log(CWL("控制连接空闲 {1} 秒；{2}", [String(idle), state.summary]))
            if state.media == nil, idle >= 9, !state.stallReported {
                state.stallReported = true
                self.log(CWL("会话停滞：验证通过后 {1} 秒没有 SETUP，正在自动重连", [String(idle)]))
                connection.cancel(); self.sessions.removeValue(forKey: id); self.connections.removeValue(forKey: id)
                DispatchQueue.main.async { [weak self] in self?.onControlStalled?() }
                return
            }
            self.armIdleCheck(connection, id: id, state: state)
        }
    }
    // MARK: - 控制面静默看门狗

    /// 控制连接建立：从现在开始才算「应该有流量」。
    private func markControlOpened() {
        let now = DispatchTime.now().uptimeNanoseconds / 1000
        watchdogLock.lock()
        controlCount += 1
        lastControlMicros = now
        silenceWarned = false
        silenceRestartAsked = false
        watchdogLock.unlock()
    }

    private func releaseControl(_ state: SessionState) {
        guard state.countedInWatchdog else { return }
        state.countedInWatchdog = false
        markControlClosed()
    }

    private func markControlClosed() {
        watchdogLock.lock()
        controlCount = max(0, controlCount - 1)
        if controlCount == 0 { lastControlMicros = 0 }
        watchdogLock.unlock()
    }

    /// 任何一段控制通道数据都算「活着」。
    private func markControlActivity() {
        let now = DispatchTime.now().uptimeNanoseconds / 1000
        watchdogLock.lock()
        lastControlMicros = now
        silenceWarned = false
        silenceRestartAsked = false
        watchdogLock.unlock()
    }

    private func startWatchdog() {
        let now = DispatchTime.now().uptimeNanoseconds / 1000
        watchdogLock.lock()
        lastControlMicros = 0
        queueAliveMicros = now
        controlCount = 0
        watchdogActive = true; silenceWarned = false; silenceRestartAsked = false; queueBlockedWarnedAt = 0
        watchdogLock.unlock()
        watchdog?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 3, repeating: 3)
        timer.setEventHandler { [weak self] in self?.watchdogTick() }
        watchdog = timer
        timer.resume()
    }

    private func stopWatchdog() {
        watchdogLock.lock(); watchdogActive = false; watchdogLock.unlock()
        watchdog?.cancel(); watchdog = nil
    }

    private func watchdogTick() {
        watchdogLock.lock()
        let active = watchdogActive
        let last = lastControlMicros
        let alive = queueAliveMicros
        let count = controlCount
        watchdogLock.unlock()
        // 探针：看 RTSP 队列是否还能执行任务。
        queue.async { [weak self] in
            guard let self else { return }
            self.watchdogLock.lock()
            self.queueAliveMicros = DispatchTime.now().uptimeNanoseconds / 1000
            self.watchdogLock.unlock()
        }
        guard active, last > 0, count > 0 else { return }
        let now = DispatchTime.now().uptimeNanoseconds / 1000
        let idle = Int((now - last) / 1_000_000)
        let stalled = Int((now - alive) / 1_000_000)
        if stalled >= 9 {
            watchdogLock.lock()
            let lastWarn = queueBlockedWarnedAt
            if now - lastWarn > 30_000_000_000 { queueBlockedWarnedAt = now }
            watchdogLock.unlock()
            if now - lastWarn > 30_000_000_000 {
                log(CWL("⚠️ RTSP 队列已 {1} 秒没有执行任何任务（队列被卡死，不是 iPhone 不发数据）", [String(stalled)]))
            }
        }
        guard idle >= 10 else { return }
        watchdogLock.lock()
        let warned = silenceWarned
        if !warned { silenceWarned = true }
        let ask = idle >= 25 && !silenceRestartAsked
        if ask { silenceRestartAsked = true }
        watchdogLock.unlock()
        if !warned {
            log(CWL("⚠️ 控制面 {1} 秒没有任何 RTSP 请求（iPhone 静默断流；RTSP 队列{2}）",
                [String(idle), stalled < 9 ? CWL("仍正常") : CWL("已卡死")]))
            DispatchQueue.main.async { [weak self] in self?.onLog?(CWL("⚠️ 控制面已静默 {1} 秒，画面会冻在最后一帧；若 25 秒仍未恢复会自动重建会话", [String(idle)])) }
        }
        if ask {
            log(CWL("控制面静默 {1} 秒，自动重建 CarPlay 会话", [String(idle)]))
            DispatchQueue.main.async { [weak self] in self?.onControlSilent?() }
        }
    }

    private func respond(_ request: RTSPRequest, state: SessionState, configuration: ReceiverConfiguration,
                         identity: AccessoryIdentity) throws -> RTSPResponse {
        switch (request.method, request.target.components(separatedBy: "?")[0]) {
        case ("OPTIONS", _): return RTSPResponse()
        case ("SETUP", _):
            guard state.cipher != nil, state.authenticated, let secret = state.verify?.mediaSecret else {
                throw ProtocolError.malformed(CWL("在配件会话通过验证前收到 SETUP"))
            }
            state.didSetup = true
            if state.media == nil {
                resetVideoStats()
                let media = CarPlayMediaSession(queue: queue, secret: secret, peerAddress: state.peerAddress,
                                                audioEnabled: configuration.audioEnabled,
                                                hevc: CarPlayInfo.effectiveCodec(configuration.videoCodec) == .h265)
                media.onLog = { [weak self] in self?.log($0) }
                if configuration.browserAudio {
                    media.onBrowserAudio = { [weak self] stream, buffer, stamp in
                        self?.videoOutput.appendAudio(buffer, stream: stream, stamp: stamp)
                    }
                }
                if let nightMode { media.setNightMode(nightMode) }
                media.onVideo = { [weak self] data, codec in
                    guard let self else { return }
                    self.noteVideoUnit(bytes: data.count)
                    #if DEBUG
                    let diagnosticArrival = ProcessInfo.processInfo.systemUptime
                    defer { self.recordPerformance(arrival: diagnosticArrival, bytes: data.count,
                        work: ProcessInfo.processInfo.systemUptime - diagnosticArrival) }
                    #endif
                    let keyframe = Self.containsRandomAccess(data, codec: codec)
                    if keyframe { self.keyframeArrived() }
                    self.videoOutput.append(data, codec: codec)
                    if configuration.zeehoAddress != nil {
                        if configuration.zeehoProfile == .zeeho62 { self.zeeho62.append(data, codec: codec, keyframe: keyframe) }
                        else { self.zeeho.append(data, codec: codec, keyframe: keyframe) }
                    }
                    if configuration.ninebotAddress != nil { self.ninebot.append(data, codec: codec, keyframe: keyframe) }
                    if let cfmoto = configuration.cfmotoProfile {
                        let output = cfmoto == .sixInch ? self.cfmoto62 : self.cfmoto5
                        output.append(data, codec: codec, keyframe: keyframe)
                    }
                    if configuration.tailingAddress != nil { self.tailing.append(data, codec: codec) }
                    if configuration.carLifeEnabled { self.carLife.append(data, codec: codec) }
                    if configuration.carLinkRelayAddress != nil { self.carLink.append(data, codec: codec) }
                    guard self.localVideoEnabled else { return }
                    if self.localSkipping {
                        guard keyframe, self.localInFlight < self.maximumLocalInFlight / 2 else { return }
                        self.localSkipping = false
                    } else if self.localInFlight >= self.maximumLocalInFlight, !keyframe {
                        self.localSkipping = true
                        self.requestKeyFrameOnQueue(reason: CWL("本机显示积压"))
                        return
                    }
                    self.localInFlight += 1
                    DispatchQueue.main.async { [weak self] in
                        #if DEBUG
                        let mainStarted = ProcessInfo.processInfo.systemUptime
                        #endif
                        self?.onVideo?(data, codec)
                        #if DEBUG
                        let mainElapsed = ProcessInfo.processInfo.systemUptime - mainStarted
                        #endif
                        self?.queue.async { [weak self] in
                            if let self {
                                self.localInFlight = max(0, self.localInFlight - 1)
                                #if DEBUG
                                self.diagnosticMainDelay = max(self.diagnosticMainDelay, mainStarted - diagnosticArrival)
                                self.diagnosticMainWork = max(self.diagnosticMainWork, mainElapsed)
                                #endif
                            }
                        }
                    }
                }
                state.media = media
            }
            return RTSPResponse(body: try state.media!.setup(request.body), contentType: "application/x-apple-binary-plist")
        case ("RECORD", _):
            guard state.media != nil else { throw ProtocolError.malformed(CWL("在 SETUP 前收到 RECORD")) }
            log(CWL("已接受 CarPlay RECORD，正在等待视频"))
            explainMissingVideo(configuration: configuration)
            return RTSPResponse()
        case ("POST", "/pair-setup"):
            guard state.cipher == nil, let setup = state.setup else { throw ProtocolError.malformed(CWL("pair-setup 不可用")) }
            let fields = try TLV8.decode(request.body)
            log(CWL("Pair-Setup 状态 {1}，方法 {2}", [String(describing: fields[6]?.first ?? 0), String(describing: fields[0]?.first.map(String.init) ?? CWL("缺失"))]))
            let body = try setup.handle(request.body)
            if setup.complete { log(CWL("Pair-Setup 已完成，已保存通过验证的控制端（下一次 verify 将正常通过）")) }
            return RTSPResponse(body: body, contentType: "application/pairing+tlv8")
        case ("POST", "/pair-verify"):
            guard state.cipher == nil, let verify = state.verify else { throw ProtocolError.malformed(CWL("pair-verify 不可用")) }
            let body = try verify.handle(request.body)
            if let fields = try? TLV8.decode(body), fields[7] != nil {
                log(CWL("本机没有这个控制端的配对记录，已回「不认识」，等 iPhone 改用 pair-setup 重新配对"))
            }
            return RTSPResponse(body: body, contentType: "application/pairing+tlv8")
        case ("GET", "/info"), ("POST", "/info"):
            // iPhone 这次的 GET /info 带了 245 字节的 plist body，说明它在「点名要什么」。
            // 记下它到底问了哪些键，方便对照真实车机的 /info 应答。
            if !request.body.isEmpty {
                if let query = try? PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                    let described = query.map { key, value -> String in
                        let text = String(describing: value)
                        return "\(key)=\(text.count > 80 ? String(text.prefix(80)) + "…" : text)"
                    }.sorted().joined(separator: "; ")
                    log(CWL("/info 请求内容：{1}", [described]))
                } else {
                    log(CWL("/info 请求内容无法解析为 plist（{1} 字节）", [String(request.body.count)]))
                }
            }
            let info = CarPlayInfo.build(configuration)
            let resourceCount = ((info["modes"] as? [String: Any])?["resources"] as? [[String: Any]])?.count ?? 0
            let audioFormatCount = (info["audioFormats"] as? [[String: Any]])?.count ?? 0
            log(CWL("回应 /info：features=0x{1}，显示 {2}×{3}@{4}，资源 {5} 个，音频格式 {6} 种，编码 {7}，hevcInfo {8}，扩展 {9}",
                [String(format: "%llx", CarPlayInfo.features(audio: configuration.audioEnabled)),
                 String(describing: configuration.width), String(describing: configuration.height),
                 String(describing: configuration.maxFPS), String(describing: resourceCount),
                 String(describing: audioFormatCount),
                 String(describing: CarPlayInfo.effectiveCodec(configuration.videoCodec).displayName),
                 info["hevcInfo"] != nil ? CWL("已声明") : CWL("未声明"),
                 String(describing: ((info["extendedFeatures"] as? [String]) ?? []).joined(separator: ","))]))
            return RTSPResponse(body: try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0),
                                contentType: "application/x-apple-binary-plist")
        case ("POST", "/auth-setup"):
            let body = try MFiSAP.respond(to: request.body, identity: identity)
            state.authenticated = true
            log(CWL("已生成 MFiSAP 响应，正在等待 iPhone 接受"))
            return RTSPResponse(body: body)
        case ("POST", "/feedback"):
            if let feedback = try state.media?.feedback() {
                return RTSPResponse(body: feedback, contentType: "application/x-apple-binary-plist")
            }
            return RTSPResponse()
        case ("POST", "/command"):
            guard state.cipher != nil else { throw ProtocolError.malformed(CWL("验证完成前收到 command")) }
            if let command = try PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                let type = command["type"] as? String ?? CWL("未知")
                log(CWL("CarPlay 命令：{1}；字段：{2}", [String(describing: type), String(describing: command.keys.sorted().joined(separator: ", "))]))
                if type == "requestUI" {
                    let url = (command["params"] as? [String: Any])?["url"] as? String
                    // "videoplayback:" is the parked-video player, which CarWithin does not offer.
                    if url == nil || url?.hasPrefix("videoplayback") == false {
                        DispatchQueue.main.async { [weak self] in self?.onCarUIRequested?() }
                    }
                }
                if type == "modesChanged", let params = command["params"] as? [String: Any] {
                    for resource in params["resources"] as? [[String: Any]] ?? [] {
                        let fields = ["resourceID", "entity", "permanentEntity"].compactMap { key -> String? in
                            guard let value = resource[key] as? NSNumber else { return nil }
                            return "\(key)=\(value)"
                        }
                        log(CWL("CarPlay 资源：{1}", [String(describing: fields.joined(separator: ", "))]))
                    }
                }

            }
            return RTSPResponse()
        case ("TEARDOWN", _):
            // Log only protocol structure, never arbitrary values or credentials.
            if let values = try? PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                let types = (values["streams"] as? [[String: Any]])?.compactMap { ($0["type"] as? NSNumber)?.intValue }
                log("CarPlay TEARDOWN details: keys=\(values.keys.sorted().joined(separator: ",")); streams=\(types.map { String(describing: $0) } ?? "absent (entire media session)")")
                if types == nil {
                    // 整会话拆除的正文只有 42 字节，把内容摊开来看有没有 reason 之类的线索。
                    let dumped = values.sorted { $0.key < $1.key }.map { "\($0.key)=\(String(describing: $0.value))" }.joined(separator: "; ")
                    let hex = request.body.map { String(format: "%02x", $0) }.joined()
                    log("TEARDOWN 正文（整会话）：\(dumped.isEmpty ? "（无键值）" : dumped)；hex=\(hex)")
                }
            } else {
                log("CarPlay TEARDOWN details: no property-list dictionary; bytes=\(request.body.count)")
            }
            // 画面已经出过之后的 TEARDOWN 是收尾（用户停止 CarPlay），不能再自动重启；
            // 只有「协商完就被拆、一帧都没出」才值得换一组会话功能重试。
            let hadVideo = state.media?.hasVideoStarted ?? false
            if try state.media?.teardown(request.body) == true {
                state.media = nil
                log("CarPlay TEARDOWN: all media stopped; control connection may remain open")
                if !state.teardownReported {
                    state.teardownReported = true
                    if hadVideo {
                        log("画面此前已出过，按用户结束会话处理，不自动重连")
                    } else {
                        DispatchQueue.main.async { [weak self] in self?.onSessionTornDown?() }
                    }
                }
            }
            return RTSPResponse()
        default:
            log(CWL("尚未实现：{1} {2}；未占用会话", [String(describing: request.method), String(describing: request.target.prefix(80))]))
            return RTSPResponse(status: 501, reason: "Not Implemented")
        }
    }
    /// 关键改动：日志先直接写进线程安全的 AppLog，再通知主线程刷界面。
    /// 这样即使主线程被卡住，日志页（另一个队列）仍然能看到 RTSP 阶段发生了什么。
    private static let logStamp: DateFormatter = {
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm:ss"; return formatter
    }()
    /// RECORD 之后 iPhone 通常 1 秒内就请求 110 视频流（21:23 成功样本）。8 秒还没有一个访问单元，
    /// 就把可能的原因一次写清：省得下次又只有「正在等待视频」一句、看不出是哪一头的问题。
    private func explainMissingVideo(configuration: ReceiverConfiguration) {
        let session = generation
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in
            // 8 秒内已经被停掉或重启过就不再提这件事，免得误导。
            guard let self, self.generation == session else { return }
            self.videoStatsLock.lock()
            let units = self.videoUnits
            self.videoStatsLock.unlock()
            guard units == 0 else { return }
            var reasons: [String] = []
            if !configuration.audioEnabled {
                reasons.append(CWL("本次 /info 里音频格式是 0 种（「声音输出」选的是手机扬声器），无线 CarPlay 一般要求至少一种音频编码，iPhone 可能因此不开始画面——可以把「声音输出」改成车机音频再启动一次对照"))
            }
            reasons.append(CWL("另一个可能是显示尺寸 {1}×{2} 不被接受，可换一个分辨率再试",
                [String(configuration.width), String(configuration.height)]))
            self.log(CWL("iPhone 一直没有请求视频流（RECORD 后已等 8 秒）：{1}", [reasons.joined(separator: CWL("；"))]))
        }
    }
    /// 每收到一个访问单元调用一次（receiver 队列）。每 300 个记一次进度：
    /// 60 FPS 下约 5 秒一条，既能确认画面在走，也不会把日志刷满。
    private func noteVideoUnit(bytes: Int) {
        videoStatsLock.lock()
        videoUnits += 1; videoBytes += bytes
        if videoFirstUnitAt == nil { videoFirstUnitAt = Date() }
        let units = videoUnits, total = videoBytes, started = videoFirstUnitAt
        let now = Date()
        let due = units % 300 == 0
            || (units != loggedVideoUnits && now.timeIntervalSince(lastVideoProgressAt ?? .distantPast) >= 8)
        if due { loggedVideoUnits = units; lastVideoProgressAt = now }
        videoStatsLock.unlock()
        guard due, let started else { return }
        let seconds = max(0.001, now.timeIntervalSince(started))
        log(CWL("视频进度：{1} 个访问单元 / {2} KB（{3} 秒，约 {4} 帧每秒）", [
            String(units), String(format: "%.0f", Double(total) / 1024),
            String(format: "%.0f", seconds), String(format: "%.0f", Double(units) / seconds)]))
    }
    private func resetVideoStats() {
        videoStatsLock.lock()
        videoUnits = 0; videoBytes = 0; videoFirstUnitAt = nil
        lastVideoProgressAt = nil; loggedVideoUnits = 0
        videoStatsLock.unlock()
    }
    /// /viewers 第一行：一眼看出本机到底有没有收到画面（浏览器没连时也能判断）。
    var videoProgress: String {
        videoStatsLock.lock()
        let units = videoUnits, total = videoBytes, started = videoFirstUnitAt
        videoStatsLock.unlock()
        guard units > 0, let started else { return CWL("视频：尚未收到画面") }
        let seconds = max(0.001, Date().timeIntervalSince(started))
        return CWL("视频：{1} 个访问单元 / {2} KB / 约 {3} 帧每秒（{4} 秒）", [
            String(units), String(format: "%.0f", Double(total) / 1024),
            String(format: "%.0f", Double(units) / seconds), String(format: "%.0f", seconds)])
    }
    private func log(_ message: String) {
        AppLog.shared.append(Self.logStamp.string(from: Date()) + "  " + message)
        DispatchQueue.main.async { [weak self] in self?.onLog?(message) }
    }
}
