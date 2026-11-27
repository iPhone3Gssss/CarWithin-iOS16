import Foundation

/// 主线程心跳看门狗。
/// `NativeReceiver.log` 会把日志丢到主线程再写 AppLog，所以主线程一旦被卡住，
/// 日志页会「突然静止」而 HTTPS 服务照常响应，很容易误判成「iPhone 不再发数据」。
/// 这里在后台队列每秒 ping 一次主线程，卡住超过 3 秒就把告警直接写进 AppLog，
/// 与主线程是否卡死无关，日志页一定能看到。
final class MainThreadWatchdog {
    static let shared = MainThreadWatchdog()
    private let lock = NSLock()
    private var lastPong = Date()
    private var blockedSince: Date?
    private var lastReport: TimeInterval = 0
    private var timer: DispatchSourceTimer?
    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    func start() {
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "TDSCarKit.watchdog"))
        source.schedule(deadline: .now() + 1, repeating: 1)
        source.setEventHandler { [weak self] in self?.tick() }
        timer = source
        source.resume()
    }

    private func tick() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.lastPong = Date(); self.lock.unlock()
        }
        lock.lock()
        let age = Date().timeIntervalSince(lastPong)
        var message: String?
        if age >= 3 {
            if blockedSince == nil { blockedSince = lastPong }
            if lastReport == 0 || age - lastReport >= 5 { lastReport = max(age, 0.001); message = "⚠️ 主线程已阻塞 \(Int(age)) 秒（界面卡住，网络与日志仍可用）" }
        } else if blockedSince != nil {
            blockedSince = nil; lastReport = 0
        }
        lock.unlock()
        if let message { AppLog.shared.append("\(Self.stamp.string(from: Date()))  \(message)") }
    }
}
