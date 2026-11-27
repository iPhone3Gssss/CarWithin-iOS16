import Foundation
import ObjectiveC
import SystemConfiguration.CaptiveNetwork
import NetworkExtension

/// 读取「当前正连着的 Wi-Fi」：名称（SSID）、信道、是否开放（无密码）。
///
/// 三条来源，从安全到激进：
///   1. `CNCopyCurrentNetworkInfo` —— 公开接口。需要 `com.apple.developer.networking.wifi-info`
///      授权（或定位授权），只给 SSID / BSSID，**拿不到信道**。
///   2. `NEHotspotNetwork.fetchCurrent` —— 公开接口，iOS 14+。除了 SSID 还能给
///      `securityType`（开放 / WEP / 个人级 WPA / 企业级），这是「自动检测加密方式」
///      唯一靠公开接口能拿到的部分；同样需要 wifi-info 授权 + 定位授权。
///   3. 私有 `MobileWiFi.framework` —— **只有它能给信道**。TrollStore 这类带
///      `platform-application` 的签名通常可以直接用，但万一它把进程带崩，下一次启动会
///      自动永久停用这条来源（见 `recoverFromPreviousCrash()`），不会反复崩。
///
/// 三条全是「尽力而为」：一条都不成功就返回 nil，界面保持手动填写——和没有这个功能时
/// 完全一样，所以不存在「读不到就连不上」的风险。
enum WiFiInfo {
    struct Snapshot {
        var ssid: String
        var bssid: String?
        /// 1…196；nil = 没能读到（保持用户原来填的值）
        var channel: UInt8?
        /// true = 开放网络（无密码）；nil = 未知
        var isOpen: Bool?
        /// 数据是谁给的，写进日志便于对照
        var source: String
    }
    struct Result {
        var snapshot: Snapshot?
        /// 每个来源的尝试结果，一行一条，直接进日志
        var notes: [String]
    }

    // MARK: - 崩溃兜底

    private static let attemptKey = "cw.wifiPrivateAttempt"
    private static let disabledKey = "cw.wifiPrivateDisabled"

    static var privateSourceDisabled: Bool { UserDefaults.standard.bool(forKey: disabledKey) }

    /// 启动时调用一次：上一次进程是在「调用私有 Wi-Fi 接口」期间没的 ⇒ 永久停用那条来源。
    /// 私有接口只会被「读取当前 Wi-Fi」这一个动作触发，崩了也就是那一下，不会影响 CarPlay。
    static func recoverFromPreviousCrash() -> String? {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: attemptKey) else { return nil }
        defaults.removeObject(forKey: attemptKey)
        defaults.set(true, forKey: disabledKey)
        defaults.synchronize()
        return CWL("上次在读取 Wi-Fi 信道时进程被系统终止（私有 MobileWiFi 接口不可用），已永久停用该来源；名称与加密方式仍会用公开接口尝试，信道改为手动填写。")
    }

    private static func markAttempt(_ running: Bool) {
        let defaults = UserDefaults.standard
        if running { defaults.set(true, forKey: attemptKey) } else { defaults.removeObject(forKey: attemptKey) }
        // 崩溃兜底依赖这次写入真的落盘，所以这里必须同步。
        defaults.synchronize()
    }

    // MARK: - 同步来源（放到后台队列调用）

    static func current(interface: String = "en0") -> Result {
        var notes: [String] = []
        var ssid: String?
        var bssid: String?
        var channel: UInt8?
        var isOpen: Bool?
        var source: String?

        // 1) 公开接口：只给 SSID/BSSID。
        if let captive = captiveSnapshot(interface: interface) {
            ssid = captive.ssid; bssid = captive.bssid; source = captive.source
            notes.append(CWL("CNCopyCurrentNetworkInfo：成功，名称「{1}」", [String(describing: captive.ssid)]))
        } else {
            notes.append(CWL("CNCopyCurrentNetworkInfo：没有数据（缺 wifi-info 授权，或当前不在 Wi-Fi 上）"))
        }

        // 2) 私有接口：唯一能给信道的来源，顺带也能独立拿到 SSID / 是否开放。
        if privateSourceDisabled {
            notes.append(CWL("私有 MobileWiFi：已停用（上次崩溃后自动关闭）"))
        } else if PrivateWiFi.isAvailable {
            markAttempt(true)
            let result = PrivateWiFi.snapshot(interface: interface)
            markAttempt(false)
            if let result {
                notes.append(CWL("私有 MobileWiFi：成功，名称「{1}」，信道 {2}，{3}",
                    [String(describing: result.ssid), result.channel.map { String($0) } ?? CWL("未知"),
                     String(describing: result.isOpen == true ? CWL("开放网络") : result.isOpen == false ? CWL("加密网络") : CWL("加密未知"))]))
                if ssid == nil || ssid != result.ssid { ssid = result.ssid; bssid = result.bssid ?? bssid; source = result.source }
                channel = result.channel
                isOpen = result.isOpen ?? isOpen
            } else {
                notes.append(CWL("私有 MobileWiFi：可加载但没有返回网络信息（可能缺少 com.apple.wifi.manager 权限）"))
            }
        } else {
            notes.append(CWL("私有 MobileWiFi：本机没有这个私有框架或符号，跳过"))
        }

        guard let name = ssid, !name.isEmpty else { return Result(snapshot: nil, notes: notes) }
        return Result(snapshot: Snapshot(ssid: name, bssid: bssid, channel: channel, isOpen: isOpen,
                                        source: source ?? "unknown"), notes: notes)
    }

    // MARK: - 公开来源 1：CaptiveNetwork

    private static func captiveSnapshot(interface: String) -> Snapshot? {
        // 没有 wifi-info 授权时，CNCopySupportedInterfaces 会返回 nil 或空数组。
        guard let interfaces = CNCopySupportedInterfaces() as? [String], interfaces.contains(interface),
              let info = CNCopyCurrentNetworkInfo(interface as CFString) as? [String: Any],
              let ssid = info[kCNNetworkInfoKeySSID as String] as? String, !ssid.isEmpty else { return nil }
        return Snapshot(ssid: ssid, bssid: info[kCNNetworkInfoKeyBSSID as String] as? String,
                        channel: nil, isOpen: nil, source: "CNCopyCurrentNetworkInfo")
    }

    // MARK: - 公开来源 2：NEHotspotNetwork（异步，由界面调用）

    /// `securityType` 是公开的加密方式来源；信道拿不到。
    static func fetchWithHotspotAPI(completion: @escaping (Snapshot?) -> Void) {
        NEHotspotNetwork.fetchCurrent { network in
            guard let network else { completion(nil); return }
            let isOpen: Bool?
            switch network.securityType {
            case .open: isOpen = true
            case .WEP, .personal, .enterprise: isOpen = false
            default: isOpen = nil
            }
            completion(Snapshot(ssid: network.ssid, bssid: network.bssid, channel: nil,
                                isOpen: isOpen, source: "NEHotspotNetwork（\(securityName(network.securityType))）"))
        }
    }

    static func securityName(_ type: NEHotspotNetworkSecurityType) -> String {
        switch type {
        case .open: return CWL("开放（无密码）")
        case .WEP: return "WEP"
        case .personal: return CWL("WPA/WPA2/WPA3 个人级")
        case .enterprise: return CWL("WPA/WPA2/WPA3 企业级")
        default: return CWL("未知")
        }
    }
}

// MARK: - 私有 MobileWiFi

/// 私有 `MobileWiFi.framework` 的最小封装：只要 SSID、信道、是否需要密码。
///
/// 全部符号都用 `dlsym` 现取，缺一个就整条退化为「不可用」，不会因为符号改名而崩。
/// 所有对象都只借用不释放（takeUnretainedValue）：一次读取泄漏几个对象远比过度释放安全，
/// 而这条路径一次会话最多走一两次。
private enum PrivateWiFi {
    private typealias ClientCreateFn = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    private typealias GetDeviceFn = @convention(c) (UnsafeMutableRawPointer?, CFString) -> UnsafeMutableRawPointer?
    private typealias CopyNetworkFn = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    private typealias GetStringFn = @convention(c) (UnsafeMutableRawPointer?) -> CFString?
    private typealias GetChannelFn = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    private typealias GetBoolFn = @convention(c) (UnsafeMutableRawPointer?) -> Bool
    private typealias GetPropertyFn = @convention(c) (UnsafeMutableRawPointer?, CFString) -> UnsafeMutableRawPointer?

    private static let handle: UnsafeMutableRawPointer? =
        dlopen("/System/Library/PrivateFrameworks/MobileWiFi.framework/MobileWiFi", RTLD_NOW)

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        guard let handle, let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }

    static var isAvailable: Bool {
        handle != nil && symbol("WiFiManagerClientCreate", as: ClientCreateFn.self) != nil
    }

    /// 返回 nil 表示这条路拿不到东西（不是崩溃）。
    static func snapshot(interface: String) -> WiFiInfo.Snapshot? {
        guard let create = symbol("WiFiManagerClientCreate", as: ClientCreateFn.self) else { return nil }
        // 参数 1 = 客户端类型，历史实现都用 1。
        guard let client = create(nil) else { return nil }

        var network: UnsafeMutableRawPointer?
        if let getDevice = symbol("WiFiManagerClientGetDevice", as: GetDeviceFn.self),
           let device = getDevice(client, interface as CFString),
           let copy = symbol("WiFiDeviceClientCopyCurrentNetwork", as: CopyNetworkFn.self) {
            network = copy(device)
        }
        if network == nil, let copy = symbol("WiFiManagerClientCopyCurrentNetwork", as: CopyNetworkFn.self) {
            network = copy(client)
        }
        guard let network else { return nil }

        guard let getSSID = symbol("WiFiNetworkGetSSID", as: GetStringFn.self),
              let rawSSID = getSSID(network) else { return nil }
        let ssid = rawSSID as String
        guard !ssid.isEmpty else { return nil }

        var bssid: String?
        if let getBSSID = symbol("WiFiNetworkGetBSSID", as: GetStringFn.self), let raw = getBSSID(network) {
            bssid = raw as String
        }

        var channel: UInt8?
        if let getChannel = symbol("WiFiNetworkGetChannel", as: GetChannelFn.self),
           let channelObject = getChannel(network),
           let value = int32Ivar(channelObject, "_channel"), (1...196).contains(value) {
            channel = UInt8(value)
        }
        if channel == nil, let getProperty = symbol("WiFiNetworkGetProperty", as: GetPropertyFn.self),
           let raw = getProperty(network, "Channel" as CFString),
           let value = number(from: raw)?.intValue, (1...196).contains(value) {
            channel = UInt8(value)
        }

        var isOpen: Bool?
        // 「开放网络」这个判断错了代价最大（会把用户存好的密码当成空密码写回去），
        // 所以优先用明确的加密标记：WEP / WPA / SAE / EAP 只要有一个成立就是加密网络；
        // 这些符号一个都没有时，才退回 WiFiNetworkRequiresPassword。
        let encryptionFlags = ["WiFiNetworkIsWEP", "WiFiNetworkIsWPA", "WiFiNetworkIsSAE", "WiFiNetworkIsEAP"]
            .compactMap { symbol($0, as: GetBoolFn.self) }
        if !encryptionFlags.isEmpty {
            isOpen = !encryptionFlags.contains { $0(network) }
        } else if let requiresPassword = symbol("WiFiNetworkRequiresPassword", as: GetBoolFn.self) {
            isOpen = !requiresPassword(network)
        }

        return WiFiInfo.Snapshot(ssid: ssid, bssid: bssid, channel: channel, isOpen: isOpen,
                                 source: "MobileWiFi(私有)")
    }

    /// 直接按 ivar 偏移读 int，不走 KVC —— KVC 遇到不存在的 key 会抛 ObjC 异常，那条路不能用在探测代码里。
    private static func int32Ivar(_ pointer: UnsafeMutableRawPointer, _ name: String) -> Int32? {
        let object: AnyObject = Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
        guard let type = object_getClass(object), let ivar = class_getInstanceVariable(type, name) else { return nil }
        return Unmanaged.passUnretained(object).toOpaque()
            .advanced(by: ivar_getOffset(ivar))
            .assumingMemoryBound(to: Int32.self).pointee
    }

    private static func number(from pointer: UnsafeMutableRawPointer) -> NSNumber? {
        let value: CFTypeRef = Unmanaged<CFTypeRef>.fromOpaque(pointer).takeUnretainedValue()
        guard CFGetTypeID(value) == CFNumberGetTypeID() else { return nil }
        return (value as! NSNumber)
    }
}
