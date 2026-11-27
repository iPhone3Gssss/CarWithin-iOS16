// SPDX-License-Identifier: GPL-3.0-or-later
// 把一轮 CarPlay 会话里所有 RTSP 请求/应答的「完整内容」留在内存里，供 /rtsp 下载。
// 日志页只写摘要，真正定位问题需要原文（尤其是 iPhone 发来的 plist）。
import Foundation

final class RTSPTrace {
    static let shared = RTSPTrace()
    private let lock = NSLock()
    private var items: [String] = []
    private var counter = 0
    /// 单条正文的抓取上限，避免 /info 之类的长响应把内存撑爆。
    private let bodyLimit = 8192

    func beginSession(_ note: String) {
        lock.lock()
        items.removeAll()
        counter = 0
        items.append("=== 新会话 \(note) ===")
        lock.unlock()
    }

    func record(request: RTSPRequest, response: RTSPResponse) {
        lock.lock()
        counter += 1
        let index = counter
        lock.unlock()

        var text = "── #\(index) \(request.method) \(request.target) (\(request.version)) ──\n"
        let headers = request.headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
        if !headers.isEmpty { text += "请求头：" + headers.joined(separator: " | ") + "\n" }
        text += "请求正文（\(request.body.count) 字节）：\n" + Self.describe(request.body, limit: bodyLimit) + "\n"
        text += "应答 \(response.status) \(response.reason)（\(response.body.count) 字节）：\n"
            + Self.describe(response.body, limit: bodyLimit) + "\n"

        lock.lock()
        items.append(text)
        if items.count > 80 { items.removeFirst(items.count - 80) }
        lock.unlock()
    }

    func snapshot() -> String {
        lock.lock(); defer { lock.unlock() }
        return items.isEmpty ? "（还没有会话）" : items.joined(separator: "\n")
    }

    /// plist 就转成可读 XML，TLV8/密文就退回十六进制。
    private static func describe(_ data: Data, limit: Int) -> String {
        guard !data.isEmpty else { return "（空）" }
        let clipped = data.count > limit ? data.prefix(limit) : data
        let suffix = data.count > limit ? "\n…（已截断，原始 \(data.count) 字节）" : ""
        if let plist = try? PropertyListSerialization.propertyList(from: clipped, format: nil),
           PropertyListSerialization.propertyList(plist, isValidFor: .xml),
           let xml = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0),
           let text = String(data: xml, encoding: .utf8) {
            return text + suffix
        }
        return hex(clipped) + suffix
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.enumerated()
            .map { $0.offset % 32 == 31 ? $0.element + "\n" : $0.element + " " }
            .joined()
    }
}
