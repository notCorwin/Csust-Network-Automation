import CoreWLAN
import Darwin
import Foundation
import HotspotCore
import Network
import ObjectiveC

struct UsableIPv4Address: Equatable, Sendable {
    let rawValue: String

    init?(_ rawValue: String) {
        let parts = rawValue.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        guard parts.count == 4, octets.count == 4 else { return nil }

        let first = octets[0], second = octets[1]
        guard first != 0, first < 224, first != 127,
              !(first == 169 && second == 254),
              !(first == 198 && (second == 18 || second == 19)) else { return nil }
        self.rawValue = rawValue
    }
}

public struct WiFiNetwork: Equatable, Sendable {
    public let interfaceName: String, ssid: String?, bssid: String?, ip: String?
    let usableAddress: UsableIPv4Address?
    public var key: String { "\(interfaceName) / \(bssid ?? "未知 BSSID") / \(ip ?? "未分配 IPv4")" }

    init(interfaceName: String, ssid: String?, bssid: String?, ip: String?) {
        self.init(interfaceName: interfaceName, ssid: ssid, bssid: bssid, ip: ip,
                  usableAddress: ip.flatMap(UsableIPv4Address.init))
    }

    fileprivate init(interfaceName: String, ssid: String?, bssid: String?, usableAddress: UsableIPv4Address?) {
        self.init(interfaceName: interfaceName, ssid: ssid, bssid: bssid, ip: usableAddress?.rawValue,
                  usableAddress: usableAddress)
    }

    private init(interfaceName: String, ssid: String?, bssid: String?, ip: String?, usableAddress: UsableIPv4Address?) {
        self.interfaceName = interfaceName
        self.ssid = ssid
        self.bssid = bssid
        self.ip = ip
        self.usableAddress = usableAddress
    }
}

public func usableIPv4(_ value: String) -> Bool {
    UsableIPv4Address(value) != nil
}

public func selectNetwork(_ networks: [WiFiNetwork]) -> WiFiNetwork? {
    networks.first { $0.ssid == AppConstants.defaultCampusSSID }
}

public func campusConnectionStatus(networks: [WiFiNetwork], permissionAuthorized: Bool, state: AppState) -> String {
    guard permissionAuthorized else { return "需要定位权限" }
    guard let net = selectNetwork(networks) else { return "未连接" }
    guard state.network == net.key else { return state.checking ? "登录中" : "未登录" }
    switch state.phase {
    case .waitingIP: return "等待分配 IP"
    case .online: return "已登录"
    case .credentials: return state.checking ? "登录中" : "认证失败"
    case .configError: return state.checking ? "登录中" : "设置有误"
    case .retry: return state.checking ? "登录中" : "重试中（第 \(state.attempt) 次）"
    default: return state.checking ? "登录中" : "未登录"
    }
}

public func shouldFallbackForAuthentication(_ state: AppState, campus: WiFiNetwork?) -> Bool {
    campus.map { state.warrantsHotspotFallback(on: $0) } ?? false
}

struct InterfaceIPv4Entry: Equatable, Sendable { let interfaceName, ip: String; let isUpAndRunning: Bool }

func selectPrimaryIPv4Addresses(from entries: [InterfaceIPv4Entry]) -> [String: UsableIPv4Address] {
    var result: [String: UsableIPv4Address] = [:]
    for entry in entries where entry.isUpAndRunning && result[entry.interfaceName] == nil {
        result[entry.interfaceName] = UsableIPv4Address(entry.ip)
    }
    return result
}

public func interfaceIPv4Addresses() -> [String: String] {
    interfaceUsableIPv4Addresses().mapValues(\.rawValue)
}

private func interfaceUsableIPv4Addresses() -> [String: UsableIPv4Address] {
    var entries: [InterfaceIPv4Entry] = [], first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0, let head = first else { return [:] }
    defer { freeifaddrs(head) }
    var cur: UnsafeMutablePointer<ifaddrs>? = head
    while let p = cur {
        cur = p.pointee.ifa_next
        guard let addr = p.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
        let up = (p.pointee.ifa_flags & UInt32(IFF_UP | IFF_RUNNING)) == UInt32(IFF_UP | IFF_RUNNING)
        var ipv4 = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        let ip = buffer.withUnsafeMutableBufferPointer { buffer -> String? in
            guard let text = inet_ntop(AF_INET, &ipv4, buffer.baseAddress, socklen_t(buffer.count)) else { return nil }
            return String(cString: text)
        }
        guard let ip else { continue }
        entries.append(.init(interfaceName: String(cString: p.pointee.ifa_name), ip: ip, isUpAndRunning: up))
    }
    return selectPrimaryIPv4Addresses(from: entries)
}

public final class WiFiMonitor: NSObject, CWEventDelegate, @unchecked Sendable {
    private let client = CWWiFiClient.shared(), lock = NSLock()
    private var monitoring = false
    public var onChange: (@Sendable () -> Void)?

    public override init() { super.init() }
    public func start() { lock.withLock { monitoring = true }; registerEvents(); onChange?() }
    public func stop() { lock.withLock { monitoring = false }; _ = try? client.stopMonitoringAllEvents() }

    private func registerEvents() {
        client.delegate = self
        for e in [CWEventType.ssidDidChange, .bssidDidChange, .linkDidChange, .powerDidChange] { _ = try? client.startMonitoringEvent(with: e) }
    }

    private func scheduleResubscribe() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.lock.withLock({ self.monitoring }) else { return }
            self.registerEvents(); self.onChange?()
        }
    }

    public func networks() -> [WiFiNetwork] {
        let addrs = interfaceUsableIPv4Addresses()
        return (client.interfaces() ?? []).compactMap { i in
            i.interfaceName.map { WiFiNetwork(interfaceName: $0, ssid: i.ssid(), bssid: i.bssid(), usableAddress: addrs[$0]) }
        }
    }

    public static func personalHotspotProfile(networks: [WiFiNetwork]) -> Bool? {
        let linked = networks.filter { $0.ssid != nil || $0.bssid != nil || $0.ip != nil }
        guard linked.count == 1, let net = linked.first, let ssid = net.ssid, ssid != AppConstants.defaultCampusSSID, net.bssid != nil,
              let profiles = CWWiFiClient().interface(withName: net.interfaceName)?.configuration()?.networkProfiles else { return nil }
        let matching = profiles.compactMap { $0 as? CWNetworkProfile }.filter { $0.ssid == ssid }
        let sel = NSSelectorFromString("isPersonalHotspot")
        guard matching.count == 1, let profile = matching.first, profile.responds(to: sel),
              let m = class_getInstanceMethod(type(of: profile), sel), method_getNumberOfArguments(m) == 2 else { return nil }
        let ret = method_copyReturnType(m); defer { free(ret) }
        switch String(cString: ret) {
        case "B": return unsafeBitCast(method_getImplementation(m), to: (@convention(c) (AnyObject, Selector) -> Bool).self)(profile, sel)
        case "c": return unsafeBitCast(method_getImplementation(m), to: (@convention(c) (AnyObject, Selector) -> Int8).self)(profile, sel) != 0
        default: return nil
        }
    }

    public func ssidDidChangeForWiFiInterface(withName _: String) { onChange?() }
    public func bssidDidChangeForWiFiInterface(withName _: String) { onChange?() }
    public func linkDidChangeForWiFiInterface(withName _: String) { onChange?() }
    public func powerStateDidChangeForWiFiInterface(withName _: String) { onChange?() }
    public func clientConnectionInterrupted() { scheduleResubscribe(); onChange?() }
    public func clientConnectionInvalidated() { scheduleResubscribe(); onChange?() }
}

public struct PathSignature: Equatable, Sendable {
    public let satisfied, usesWiFi, usesEthernet, isExpensive: Bool
    public let interfaces, gateways: [String]
    public init(_ path: NWPath) {
        satisfied = path.status == .satisfied; usesWiFi = path.usesInterfaceType(.wifi)
        usesEthernet = path.usesInterfaceType(.wiredEthernet); isExpensive = path.isExpensive
        interfaces = path.availableInterfaces.map(\.name).sorted(); gateways = path.gateways.map(\.debugDescription).sorted()
    }
}

public func shouldPauseCampusSearchForHotspot(enabled: Bool, phase: HotspotPhase) -> Bool {
    guard enabled else { return false }
    switch phase {
    case .browsing, .activating, .joining, .confirming, .retrying: return true
    case .disabled, .suspended, .waitingForNetwork, .networkAvailable, .failed: return false
    }
}

public func fallbackCooldownSeconds(consecutiveFallbacks: Int) -> Int { min(120 * (1 << min(max(0, consecutiveFallbacks - 1), 3)), 600) }
public func campusCandidateEligible(rssi: Int, replacingHotspot: Bool) -> Bool { !replacingHotspot || rssi >= -72 }
public func maySelectCampus(networks: [WiFiNetwork], permissionAuthorized: Bool, ownedHotspotSSID: String?) -> Bool {
    permissionAuthorized && networks.allSatisfy { $0.ssid.map { $0 == ownedHotspotSSID } ?? ($0.bssid == nil && $0.ip == nil) }
}
public func verifiedHotspotSSID(_ ssid: String?, bssid: String?, networks: [WiFiNetwork]) -> String? {
    guard let ssid, let bssid, networks.contains(where: { $0.ssid == ssid && $0.bssid == bssid }) else { return nil }
    return ssid
}

public struct ConfirmedHotspot: Codable, Equatable, Sendable { public let ssid, bssid: String; public let confirmedAt: Date }

public final class HotspotIdentityCache: @unchecked Sendable {
    private let defaults: UserDefaults, key = "confirmedHotspot.v1", lock = NSLock()
    private var saved: ConfirmedHotspot?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        saved = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(ConfirmedHotspot.self, from: $0) }
    }

    public func remember(ssid: String, bssid: String, now: Date = Date()) {
        let id = ConfirmedHotspot(ssid: ssid, bssid: bssid, confirmedAt: now)
        guard !ssid.isEmpty, !bssid.isEmpty, let data = try? JSONEncoder().encode(id) else { return }
        lock.withLock { saved = id; defaults.set(data, forKey: key) }
    }

    public func matching(networks: [WiFiNetwork], now: Date = Date()) -> ConfirmedHotspot? {
        lock.withLock {
            guard let s = saved else { return nil }
            guard !s.ssid.isEmpty, !s.bssid.isEmpty, now >= s.confirmedAt, now.timeIntervalSince(s.confirmedAt) < 30 * 86400 else {
                saved = nil; defaults.removeObject(forKey: key); return nil
            }
            return networks.contains(where: { $0.ssid == s.ssid && $0.bssid == s.bssid && $0.ip != nil }) ? s : nil
        }
    }
}

public enum WiFiControlIssue: Equatable, Sendable { case occupied, unavailable }
public func hotspotRecognition(profile: Bool?, cachedMatch: Bool, pathExpensive: Bool = false) -> Bool? { profile ?? (cachedMatch || pathExpensive ? true : nil) }

public func personalHotspotStatus(
    networks: [WiFiNetwork], permissionAuthorized: Bool, ownedSSID: String?, ownedBSSID: String?,
    sleeping: Bool, controlIssue: WiFiControlIssue?, phase: HotspotPhase,
    recognizedHotspot: Bool? = nil
) -> String {
    if sleeping { return "已暂停" }
    guard permissionAuthorized else { return "需要定位权限" }
    if verifiedHotspotSSID(ownedSSID, bssid: ownedBSSID, networks: networks) != nil || recognizedHotspot == true { return "已连接" }
    if controlIssue == .occupied { return "其他应用占用" }
    if controlIssue == .unavailable { return "控制权获取失败" }
    switch phase {
    case .activating, .joining, .confirming: return "连接中"
    case .browsing: return "查找中"
    case .retrying: return "暂不可用，重试中"
    case .failed: return "暂不可用"
    case .waitingForNetwork: return "准备中"
    case .suspended: return "已暂停"
    case .disabled, .networkAvailable: break
    }
    if recognizedHotspot == false { return "未连接" }
    return networks.contains { ($0.ssid != nil && $0.ssid != AppConstants.defaultCampusSSID) || ($0.ssid == nil && $0.bssid != nil) } ? "无法识别" : "未连接"
}

public enum CampusSearchResult: Equatable, Sendable { case connected, absent, associationFailed, failed(String), cancelled }

@MainActor
public final class WiFiRecovery {
    private var inFlightTask: Task<Void, Never>?, nextAttempt = ContinuousClock.now
    public var onResult: ((CampusSearchResult) -> Void)?
    public var canRequest: Bool { inFlightTask == nil && ContinuousClock.now >= nextAttempt }

    public init() {}
    public func cancel() { inFlightTask?.cancel() }
    public func waitUntilIdle() async { await inFlightTask?.value }

    public func request(snapshot: EngineSnapshot, ownedHotspotSSID: String?) {
        let current = snapshot.read()
        guard canRequest, maySelectCampus(networks: current.networks, permissionAuthorized: current.permissionAuthorized, ownedHotspotSSID: ownedHotspotSSID) else { return }
        let gen = current.generation
        let stillNeeded: @Sendable () -> Bool = {
            let s = snapshot.read()
            return !Task.isCancelled && s.generation == gen && maySelectCampus(networks: s.networks, permissionAuthorized: s.permissionAuthorized, ownedHotspotSSID: ownedHotspotSSID)
        }
        inFlightTask = Task { @MainActor [weak self] in
            let result = await Self.connect(ownedHotspotSSID: ownedHotspotSSID, stillNeeded: stillNeeded)
            guard let self else { return }
            self.inFlightTask = nil
            self.nextAttempt = Task.isCancelled ? .now : .now.advanced(by: .seconds(ownedHotspotSSID != nil ? 90 : 15))
            if !Task.isCancelled { self.onResult?(result) }
        }
    }

    nonisolated private static func connect(ownedHotspotSSID: String?, stillNeeded: @escaping @Sendable () -> Bool) async -> CampusSearchResult {
        guard stillNeeded() else { return .cancelled }
        let interfaces = CWWiFiClient().interfaces() ?? []
        guard !interfaces.isEmpty else { return .failed("未找到 Wi-Fi 接口，请检查系统网络设置。") }
        let campusSSID = AppConstants.defaultCampusSSID
        let campusSSIDData = Data(campusSSID.utf8)
        func mayReplace() -> Bool { interfaces.allSatisfy { $0.ssid().map { $0 == ownedHotspotSSID } ?? ($0.bssid() == nil) } }
        var scanned = false, scanFail = false, assocFail = false
        for iface in interfaces {
            guard stillNeeded(), mayReplace() else { return .cancelled }
            do {
                if !iface.powerOn() {
                    try iface.setPower(true)
                    for _ in 0..<15 { guard stillNeeded(), mayReplace() else { return .cancelled }; try? await Task.sleep(for: .milliseconds(100)) }
                }
                guard stillNeeded(), mayReplace() else { return .cancelled }
                let candidates = try iface.scanForNetworks(withSSID: campusSSIDData)
                    .filter { $0.ssid == campusSSID && $0.supportsSecurity(.none) && !$0.ibss && campusCandidateEligible(rssi: $0.rssiValue, replacingHotspot: ownedHotspotSSID != nil) }
                    .sorted { $0.rssiValue > $1.rssiValue }
                scanned = true
                for net in candidates {
                    guard stillNeeded(), mayReplace() else { return .cancelled }
                    do { try iface.associate(to: net, password: nil); return .connected } catch { assocFail = true }
                }
            } catch { scanFail = true }
        }
        guard stillNeeded() else { return .cancelled }
        return assocFail ? .associationFailed : (scanFail || !scanned) ? .failed("扫描校园 Wi-Fi 失败；请检查系统 Wi-Fi 设置与定位权限。") : .absent
    }
}
