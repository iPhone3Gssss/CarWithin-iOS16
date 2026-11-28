// SPDX-License-Identifier: GPL-3.0-or-later
// Native event/video session adapted from PlayPort's AirPlaySession and media engine.
import Foundation
import CryptoKit
import AVFoundation

final class CarPlayMediaSession {
    private let queue: DispatchQueue
    private let secret: SymmetricKey
    private let peerAddress: String
    private var eventListener: MediaTCPListener?
    private var videoListener: MediaTCPListener?
    private var event: MediaTCPConnection?
    private var video: MediaTCPConnection?
    private var timing: MediaTiming?
    private var audio: [Int: CarPlayAudio] = [:]
    private let audioEnabled: Bool
    private let hevc: Bool
    private var eventCipher: ControlCipher?
    private var eventParser = RTSPParser(allowResponses: true)
    private var screen: ScreenStream?
    private var cseq = 0
    private var videoPackets = 0
    private var videoBytes = 0
    var onLog: ((String) -> Void)?
    var onBrowserAudio: ((Int, AVAudioPCMBuffer, UInt64) -> Void)?
    var onVideo: ((Data, VideoCodec) -> Void)?
    init(queue: DispatchQueue, secret: SymmetricKey, peerAddress: String, audioEnabled: Bool, hevc: Bool) {
        self.queue = queue; self.secret = secret; self.peerAddress = peerAddress
        self.audioEnabled = audioEnabled; self.hevc = hevc
    }
    func setup(_ data: Data) throws -> Data {
        guard let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw ProtocolError.malformed(CWL("SETUP 属性列表"))
        }
        onLog?(CWL("SETUP 字段：{1}", [String(describing: values.keys.sorted().joined(separator: ", "))]))
        var response: [String: Any] = [:]
        if let streams = values["streams"] as? [[String: Any]] {
            var replies: [[String: Any]] = []
            for stream in streams {
                guard let type = stream["type"] as? NSNumber else { throw ProtocolError.malformed(CWL("媒体流类型")) }
                onLog?(CWL("已请求媒体流 {1}，音频格式 {2}", [String(describing: type), String(describing: (stream["audioFormat"] as? NSNumber)?.stringValue ?? CWL("无"))]))
                if [100, 101, 102].contains(type.intValue), audioEnabled {
                    guard eventListener != nil, let connectionID = stream["streamConnectionID"] as? NSNumber,
                          let bits = stream["audioFormat"] as? NSNumber else { throw ProtocolError.malformed(CWL("音频 SETUP 字段")) }
                    let format = try ReceiverAudioFormat(bits: bits.uint64Value)
                    let audioType = (stream["audioType"] as? String ?? "").lowercased()
                    let requestsMicrophone = type.intValue == 100 && ["telephony", "speechrecognition", "default"].contains(audioType)
                        && ((stream["input"] as? Bool) == true || (stream["dataPort"] as? NSNumber)?.intValue ?? 0 > 0)
                    // 全字段记一行：14:00 这轮 100 在回包后约 0.2 秒就被 TEARDOWN，当时只打了
                    // type/audioFormat，看不出 iPhone 是按什么类型协商的（audioType、input、
                    // spatialFormat 都可能关键）。长值只记长度，避免刷屏。
                    onLog?(CWL("媒体流 {1} 请求字段：{2}", [String(describing: type),
                        stream.keys.sorted().map { key in
                            let value = stream[key]
                            if let data = value as? Data, data.count > 32 { return "\(key)=<\(data.count) 字节>" }
                            return "\(key)=\(String(describing: value ?? ""))"
                        }.joined(separator: ", ")]))
                    if requestsMicrophone {
                        // 不建麦克风：录音状态会让 iOS 不再自动开画中画（14:00:51 实测失败），
                        // 还会再触发一次类别/路由切换，把刚建好的语音流一起带走。
                        onLog?(CWL("iPhone 请求了语音上行（audioType={1}），本次不启用麦克风",
                                   [audioType.isEmpty ? CWL("缺失") : audioType]))
                    }
                    audio.removeValue(forKey: type.intValue)?.stop()
                    let output = try CarPlayAudio(secret: secret, peerAddress: peerAddress,
                        connectionID: connectionID.uint64Value, format: format, microphonePort: nil)
                    output.onLog = { [weak self] in self?.onLog?($0) }
                    // Keep calls and Siri on the iPhone; only intended playback goes to LAN viewers.
                    if let onBrowserAudio, !requestsMicrophone, !["telephony", "speechrecognition"].contains(audioType) {
                        let streamType = type.intValue
                        output.onBrowserAudio = { buffer, stamp in onBrowserAudio(streamType, buffer, stamp) }
                    }
                    audio[type.intValue] = output
                    replies.append(["type": type, "dataPort": output.dataPort, "controlPort": output.controlPort,
                                    "streamConnectionID": connectionID])
                    onLog?(CWL("音频流 {1} 已就绪：{2} {3} Hz / {4} 声道", [String(describing: type), String(describing: format.name), String(describing: format.sampleRate), String(describing: format.channels)]))
                    onLog?(CWL("音频流 {1} 回包只含 type/dataPort/controlPort/streamConnectionID，未声明输入口；若这一行之后紧跟 TEARDOWN，问题在回包缺字段", [String(describing: type)]))
                    continue
                }
                guard type.intValue == 110, let connectionID = stream["streamConnectionID"] as? NSNumber else {
                    throw ProtocolError.malformed(CWL("不支持的媒体流类型 {1}", [String(describing: type)]))
                }
                guard eventListener != nil else { throw ProtocolError.malformed(CWL("初始 SETUP 前请求了屏幕流")) }
                video?.stop(); video = nil; videoListener?.stop()
                screen = ScreenStream(secret: secret, connectionID: connectionID.uint64Value)
                videoPackets = 0
                videoBytes = 0
                let listener = try MediaTCPListener(queue: queue, peerAddress: peerAddress); videoListener = listener
                listener.onConnection = { [weak self] connection in
                    guard let self, self.video == nil else { connection.stop(); return }
                    self.video = connection; self.onLog?(CWL("视频 TCP 通道已连接"))
                    connection.onBytes = { [weak self] bytes in
                        guard let self, let screen = self.screen else { return }
                        self.videoBytes += bytes.count
                        do {
                            for unit in try screen.append(bytes) {
                                self.videoPackets += 1
                                if self.videoPackets <= 2 {
                                    self.onLog?(CWL("已解码 {1} 访问单元 {2}（{3} 字节）", [String(describing: screen.codec.displayName), String(describing: self.videoPackets), String(describing: unit.count)]))
                                }
                                self.onVideo?(unit, screen.codec)
                            }
                        } catch { self.onLog?(CWL("视频数据被拒绝：{1}", [String(describing: error)])); throw error }
                    }
                    connection.onClose = { [weak self] in self?.video = nil; self?.onLog?(CWL("视频通道已关闭")) }
                    connection.start()
                    self.recoverFirstVideoUnit(on: connection, attempt: 1)
                }
                replies.append(["type": 110, "dataPort": listener.port])
                onLog?(CWL("视频监听器已在端口 {1} 就绪", [String(describing: listener.port)]))
            }
            response["streams"] = replies
        } else {
            guard eventListener == nil else { throw ProtocolError.malformed(CWL("重复的初始 SETUP")) }
            let timingPort = (values["timingPort"] as? NSNumber)?.intValue ?? 0
            guard (0...65535).contains(timingPort) else { throw ProtocolError.malformed(CWL("时钟同步端口")) }
            timing = try MediaTiming(queue: queue, peerAddress: peerAddress, peerPort: UInt16(timingPort))
            let listener = try MediaTCPListener(queue: queue, peerAddress: peerAddress); eventListener = listener
            listener.onConnection = { [weak self] connection in self?.acceptEvent(connection) }
            let proposed = values["features"] as? [String]
            if let proposed {
                onLog?(CWL("iPhone 提议的会话功能：{1}", [String(describing: proposed.joined(separator: ", "))]))
            }
            // CarPlay 的画面在 AirPlay 里走「备用屏」通道：真实车机都会确认 altScreen / mainBuffered，
            // 只回 viewAreas 时 iPhone 认不出可用屏幕，后续不会发 110 屏幕流（v7 实测就是这种情况）。
            // 默认回「iPhone 提议 ∩ 我们支持」，可用 /features?session=limited 退回只回 viewAreas 做对照。
            var supported: Set<String> = ["uiContext", "viewAreas", "cornerMasks", "focusTransfer",
                                          "mainBuffered", "altScreen", "enhancedSiri", "h.264Level5.1"]
            if hevc { supported.insert("hevc") }
            // 默认只回 viewAreas 一类基础功能：/info 只有一块显示，声明 altScreen/mainBuffered
            // 就是合约违约，iPhone 拿到 /info 立刻 TEARDOWN。要 A/B 用 /features?session=full。
            // 这里不再读持久化的 cw.limitedFeatures：旧版本留下的 false 会让每次会话都在
            // 「声明 altScreen 却兑不出两显示树」的违约状态下启动（v27 首轮就是这么翻车的）。
            let limited = !CarPlayInfo.fullSessionFeatures
            let features: [String]
            if limited {
                // 选了 H.265 时 /info 会带 hevcInfo；此时会话功能里也必须确认 hevc，
                // 否则 iOS 拿到 /info 发现「声明不支持 hevc、却给了 hevcInfo」，与 altScreen 那次
                // 一样判定合约违约，立刻 TEARDOWN（v26 实测：H.265 每次都在 /info 后 0.07 秒拆会话）。
                features = (proposed ?? []).filter { $0 == "viewAreas" || ($0 == "hevc" && hevc) }
            } else if let proposed, !proposed.isEmpty {
                features = proposed.filter { supported.contains($0) }
            } else {
                features = hevc ? ["hevc", "viewAreas"] : ["viewAreas"]
            }
            response = ["eventPort": listener.port, "timingPort": timing!.port, "enabledFeatures": features]
            // 音频输出必须赶在第一条音频流 SETUP 之前调好：首包才改路由会让 iPhone 当场
            // 把刚建好的音频流 TEARDOWN（13:39 日志：102 只收到 1 个包就被拆）。
            // 这里是初始 SETUP，离音频协商还有约 5 秒，是唯一不打扰 iPhone 建流的窗口。
            if audioEnabled { CarPlayAudio.prepareOutputRoute(onLog: onLog) }
            onLog?(CWL("事件/时钟同步监听器已就绪：{1}/{2}（本次 SETUP 无 streams，已回应 enabledFeatures={3}{4}）", [String(describing: listener.port), String(describing: timing!.port), String(describing: features.joined(separator: ",")), limited ? CWL("，对照模式") : ""]))
        }
        return try PropertyListSerialization.data(fromPropertyList: response, format: .binary, options: 0)
    }

    private func recoverFirstVideoUnit(on connection: MediaTCPConnection, attempt: Int) {
        queue.asyncAfter(deadline: .now() + (attempt == 1 ? 2 : 3)) { [weak self, weak connection] in
            guard let self, let connection, self.video === connection, self.videoPackets == 0 else { return }
            let sent = self.requestKeyFrame()
            self.onLog?(CWL("等待首帧：视频 TCP 已读 {1} 字节，第 {2} 次关键帧请求{3}", [String(describing: self.videoBytes), String(describing: attempt), String(describing: sent ? CWL("已发送") : CWL("未发送"))]))
            if attempt < 2 { self.recoverFirstVideoUnit(on: connection, attempt: attempt + 1) }
        }
    }
    private func acceptEvent(_ connection: MediaTCPConnection) {
        // iOS 16 上事件通道会「先连、断、再连」：第二次连接到达时槽位里还是旧连接，
        // 直接拒掉新连接会让槽位最终为空，hasEventChannel 恒 false，关键帧请求永远不发。
        // 改成顶替旧连接（stop() 不触发 onClose，回调都在同一串行队列上）。
        if let old = event { old.stop() }
        event = connection
        eventCipher = ControlCipher(readKey: PairVerify.derive(secret, salt: "Events-Salt", info: "Events-Read-Encryption-Key"),
            writeKey: PairVerify.derive(secret, salt: "Events-Salt", info: "Events-Write-Encryption-Key"))
        onLog?(CWL("加密事件通道已连接"))
        connection.onBytes = { [weak self, weak connection] bytes in
            guard let self, let connection, let cipher = self.eventCipher else { return }
            for request in try self.eventParser.append(cipher.receive(bytes)) {
                if request.method.hasPrefix("RTSP/") || request.method.hasPrefix("HTTP/") {
                    self.handleEventResponse(request)
                    continue
                }
                try connection.send(cipher.encrypt(RTSPResponse().encoded(for: request)))
            }
        }
        connection.onClose = { [weak self] in self?.event = nil; self?.eventCipher = nil; self?.onLog?(CWL("事件通道已关闭")) }
        connection.start()
        flushNightMode()
    }
    var hasEventChannel: Bool { event != nil && eventCipher != nil }
    /// 画面是否真的开始过：用来区分「iPhone 判定协商失败拆会话」和「用户主动停止」。
    var hasVideoStarted: Bool { videoPackets > 0 }
    /// iPhone 是否已经为 110 画面流协商好端口。没有端口时发关键帧请求只会换回 408，
    /// 实测会把事件通道搅乱（v23 第二次会话因此多停了 45 秒）。
    var readyForVideo: Bool { videoListener != nil }
    /// Full multitouch state: every slot is reported each time; missing slots report up.
    func touch(_ contacts: [CarPlayInfo.TouchContact]) {
        _ = sendHID(CarPlayInfo.HID.touch, CarPlayInfo.touchReport(contacts), label: CWL("触控"))
    }
    /// Momentary HID key: the press report followed by the all-released report.
    func pressHID(_ uuid: String, _ report: Data, release: Data) {
        guard sendHID(uuid, report, label: CWL("按键")) else { onLog?(CWL("按键未发送：事件通道尚未连接")); return }
        _ = sendHID(uuid, release, label: CWL("按键"))
    }
    func requestSiri() {
        guard sendCommand(["type": "requestSiri", "params": ["siriAction": 2]], label: "Siri") != nil else {
            onLog?(CWL("Siri 未发送：事件通道尚未连接")); return
        }
        _ = sendCommand(["type": "requestSiri", "params": ["siriAction": 3]], label: "Siri")
    }
    /// 想要的外观（目标值）。iPhone 回 200 之前一直留着，被拒就按阶梯重发。
    ///
    /// 这里以前是「写进 TCP 就算成功」：`13:39` 的日志里 `POST /command` 在 5 秒后换回 408，
    /// 我们却照样打了「已通知 iPhone 切换为白天外观」。原因是 iPhone 要到 `/info` 之后才开始
    /// 处理事件通道，在此之前发的第一条命令一定过期作废（响应里连 CSeq 都没有）。
    private var nightModeTarget: Bool?
    /// iPhone 已经确认（回过 200）的值，避免来回重发同一状态。
    private var nightModeConfirmed: Bool?
    /// 在途 `setNightMode` 的 CSeq；nil 表示没有在途请求。
    private var nightModeInFlight: Int?
    /// 在途请求实际带出去的值。确认时以此为准，防止「在途期间用户又改了目标值」把状态记错。
    private var nightModeSentValue: Bool?
    private var nightModeAttempts = 0
    private static let nightModeAttemptLimit = 3

    func setNightMode(_ night: Bool) {
        nightModeTarget = night
        nightModeAttempts = 0
        flushNightMode()
    }
    private func flushNightMode() {
        guard let target = nightModeTarget, hasEventChannel, nightModeInFlight == nil else { return }
        guard target != nightModeConfirmed else { nightModeTarget = nil; return }
        guard nightModeAttempts < Self.nightModeAttemptLimit else {
            nightModeTarget = nil
            onLog?(CWL("夜间模式下发失败（iPhone 连续拒绝 {1} 次），本次会话保持 iPhone 自己的外观",
                       [String(describing: nightModeAttempts)]))
            return
        }
        guard let sent = sendCommand(["type": "setNightMode", "params": ["nightMode": target]], label: CWL("夜间模式")) else { return }
        nightModeInFlight = sent
        nightModeSentValue = target
        nightModeAttempts += 1
        scheduleNightModeTimeout(sent)
    }
    /// 既没有 200 也没有 408 时的兜底：清掉在途标记，交给阶梯重发。
    private func scheduleNightModeTimeout(_ sequence: Int) {
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.nightModeInFlight == sequence else { return }
            self.nightModeInFlight = nil
            self.onLog?(CWL("夜间模式 8 秒没有回音，重发"))
            self.flushNightMode()
        }
    }
    /// 事件通道上回来的应答。只有 `setNightMode` 需要「确认才算成功」，其余的仍只在失败时记一行。
    private func handleEventResponse(_ response: RTSPRequest) {
        let sequence = response.headers["cseq"].flatMap { Int($0) }
        let accepted = response.target == "200"
        // 408 是 iPhone 的读超时，响应里不带 CSeq；早段只有夜间模式一条在途命令，
        // 认领它比只打一句「不知道是谁」有用。
        let belongsToNightMode = nightModeInFlight != nil && (sequence == nil || sequence == nightModeInFlight)
        if belongsToNightMode {
            nightModeInFlight = nil
            if accepted {
                let value = nightModeSentValue ?? false
                nightModeSentValue = nil
                nightModeConfirmed = value
                onLog?(CWL("iPhone 已确认切换为{1}外观", [String(describing: value ? CWL("夜间") : CWL("白天"))]))
                // 在途期间目标值又改过：继续把新值发出去（flush 内部会比对 confirmed）。
                if nightModeTarget != nil { flushNightMode() }
            } else {
                nightModeSentValue = nil
                onLog?(CWL("夜间模式第 {1} 次被拒（状态 {2}），1.5 秒后重发",
                           [String(describing: nightModeAttempts), String(describing: response.target)]))
                queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.flushNightMode() }
            }
            return
        }
        guard !accepted else { return }
        onLog?(CWL("iPhone 拒绝了事件命令（状态 {1}，CSeq {2}）",
                   [String(describing: response.target), sequence.map { String($0) } ?? CWL("缺失")]))
    }
    private func sendHID(_ uuid: String, _ report: Data, label: String) -> Bool {
        sendCommand(["type": "hidSendReport", "uuid": uuid, "hidReport": report], label: label) != nil
    }
    /// Asks the iPhone to encode an IDR/IRAP picture now. CarPlay only sends one keyframe at stream
    /// start, so every decoder recovery and every late browser viewer depends on this command.
    func requestKeyFrame() -> Bool { sendCommand(["type": "forceKeyFrame"], label: CWL("关键帧请求")) != nil }
    /// Car-initiated command on the encrypted event channel (same framing as HID reports).
    /// 返回本次请求的 CSeq（写失败返回 nil），需要确认的命令靠它认领应答。
    private func sendCommand(_ command: [String: Any], label: String) -> Int? {
        guard let event, let eventCipher else { return nil }
        do {
            let body = try PropertyListSerialization.data(fromPropertyList: command, format: .binary, options: 0)
            cseq += 1
            let sequence = cseq
            let header = "POST /command RTSP/1.0\r\nContent-Type: application/x-apple-binary-plist\r\nContent-Length: \(body.count)\r\nCSeq: \(sequence)\r\n\r\n"
            try event.send(eventCipher.encrypt(Data(header.utf8) + body))
            return sequence
        } catch { onLog?(CWL("{1}写入失败：{2}", [String(describing: label), String(describing: error)])); event.stop(); return nil }
    }
    func stop() {
        nightModeTarget = nil; nightModeConfirmed = nil; nightModeInFlight = nil
        nightModeSentValue = nil; nightModeAttempts = 0
        audio.values.forEach { $0.stop() }; audio.removeAll()
        CarPlayAudio.endMediaSession()
        eventListener?.stop(); videoListener?.stop(); event?.stop(); video?.stop(); timing?.stop()
        eventListener = nil; videoListener = nil; event = nil; video = nil; timing = nil; screen = nil; eventCipher = nil
    }
    func feedback() throws -> Data? {
        guard !audio.isEmpty, let timing else { return nil }
        let streams = audio.map { $0.value.feedback(type: $0.key, ntp: timing.timestamp()) }
        return try PropertyListSerialization.data(fromPropertyList: ["streams": streams], format: .binary, options: 0)
    }
    /// A stream-specific teardown must not terminate the other live streams.
    func teardown(_ body: Data) throws -> Bool {
        guard !body.isEmpty, let values = try PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any],
              let streams = values["streams"] as? [[String: Any]] else { stop(); return true }
        for stream in streams {
            guard let type = stream["type"] as? NSNumber else { continue }
            if type.intValue == 110 { video?.stop(); video = nil; videoListener?.stop(); videoListener = nil; screen = nil }
            audio.removeValue(forKey: type.intValue)?.stop()
        }
        return false
    }
    deinit { stop() }
}
