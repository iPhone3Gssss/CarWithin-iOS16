import Foundation
import Network

/// 判断本机能否经由 Wi-Fi「回连到自身」。iOS 的 AirPlay 客户端要从本机连到本机的
/// 监听端口，这条路径要穿过 AP 再回来（hairpin）。很多路由器 / OpenWrt 默认不允许
/// 同一个客户端自己绕出去再回来，表现就是「手机收到启动请求却从不发起 TCP 连接」。
final class NetworkSelfTest {
    private var listener: NWListener?
    private var connection: NWConnection?
    private var finished = false
    private var timeout: DispatchWorkItem?
    private let onResult: (String) -> Void

    init(onResult: @escaping (String) -> Void) { self.onResult = onResult }

    func start(address: String, timeout seconds: TimeInterval = 6) {
        guard let listener = try? NWListener(using: .tcp, on: .any) else {
            onResult(CWL("自检：无法创建临时监听器")); return
        }
        self.listener = listener
        listener.newConnectionHandler = { incoming in incoming.cancel() }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state, let port = listener.port else { return }
            let target = NWConnection(host: NWEndpoint.Host(address), port: port, using: .tcp)
            self.connection = target
            target.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.finish(CWL("自检：本机经 Wi-Fi 回连 {1}:{2} 成功（hairpin 可用）",
                        [String(describing: address), String(describing: port.rawValue)]))
                case .failed(let error):
                    self.finish(CWL("自检：本机经 Wi-Fi 回连 {1}:{2} 失败：{3}",
                        [String(describing: address), String(describing: port.rawValue),
                         String(describing: error.localizedDescription)]))
                case .waiting(let error):
                    self.finish(CWL("自检：本机经 Wi-Fi 回连 {1}:{2} 被拒绝：{3}（hairpin 多半被封）",
                        [String(describing: address), String(describing: port.rawValue),
                         String(describing: error.localizedDescription)]))
                default: break
                }
            }
            target.start(queue: .main)
        }
        listener.start(queue: .main)
        let work = DispatchWorkItem { [weak self] in
            self?.finish(CWL("自检：本机经 Wi-Fi 回连 {1} 超时（hairpin 很可能被封）", [String(describing: address)]))
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func finish(_ message: String) {
        guard !finished else { return }
        finished = true
        timeout?.cancel(); timeout = nil
        connection?.cancel(); connection = nil
        listener?.cancel(); listener = nil
        onResult(message)
    }
}
