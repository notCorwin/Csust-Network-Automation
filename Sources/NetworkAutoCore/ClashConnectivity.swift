import Darwin
import Foundation
import HotspotCore

public enum InternetStatus: Equatable, Sendable {
    case online, dnsStalled, unknown, clashUnavailable, offline
    public var title: String {
        switch self {
        case .online: "已连接"
        case .dnsStalled: "异常（DNS 连接停滞）"
        case .unknown: "检测中（暂无近期流量）"
        case .clashUnavailable: "Clash 未就绪"
        case .offline: "未连接"
        }
    }
    public var isConnected: Bool { self == .online }
}

public enum ClashEndpoint: Equatable, Hashable, Sendable {
    case unixSocket(String)
    case http(URL, secret: String?)

    public var displayDescription: String {
        switch self {
        case .unixSocket(let p): "Unix Socket (\(URL(fileURLWithPath: p).lastPathComponent))"
        case .http(let u, _): u.absoluteString
        }
    }

    public static func parse(_ raw: String, secret: String? = nil) -> ClashEndpoint? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.contains("\r"), !s.contains("\n") else { return nil }
        if s.hasPrefix("/") { return .unixSocket(s) }
        let candidate = (s.hasPrefix("http://") || s.hasPrefix("https://")) ? s : (s.contains(":") ? "http://\(s)" : "")
        guard let url = URL(string: candidate), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return nil }
        return .http(url, secret: secret)
    }
}

public struct ClashConnectivityDiagnostics: Equatable, Sendable {
    public var sourceDescription = "等待初始化…", endpointDescription: String?, lastVerifiedAt: Date?
    public init() {}
}

public struct ClashConnections: Decodable, Sendable {
    public let downloadTotal: Int64
    public let connections: [Connection]?

    public struct Connection: Decodable, Sendable {
        public let id: String, metadata: Metadata, download: Int64, upload: Int64, chains: [String]
        public struct Metadata: Decodable, Sendable { public let host, destinationPort, network, type: String; public let destinationIP: String? }

        var isDNSCandidate: Bool {
            metadata.type == "Inner" && ["53", "443", "853"].contains(metadata.destinationPort)
                && ["tcp", "udp"].contains(metadata.network.lowercased()) && metadata.destinationIP?.isEmpty == false
                && !Self.isLocalAddress(metadata.destinationIP) && !chains.contains { ["REJECT", "REJECT-DROP"].contains($0.uppercased()) }
        }

        var isInternetCandidate: Bool {
            guard let outbound = chains.first?.uppercased(), !["DIRECT", "REJECT", "REJECT-DROP", "PASS", "COMPATIBLE"].contains(outbound),
                  metadata.destinationPort == "443", ["tcp", "udp"].contains(metadata.network.lowercased()) else { return false }
            let host = metadata.host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return host.contains(".") && !host.contains(":") && !host.allSatisfy({ $0.isNumber || $0 == "." })
                && ![".local", ".lan", ".internal", ".localhost"].contains(where: host.hasSuffix)
                && host != "csust.edu.cn" && !host.hasSuffix(".csust.edu.cn") && !Self.isLocalAddress(metadata.destinationIP)
        }

        private static func isLocalAddress(_ value: String?) -> Bool {
            guard let value, !value.isEmpty else { return false }
            let o = value.split(separator: ".").compactMap { UInt8($0) }
            if o.count == 4 {
                return o[0] == 0 || o[0] == 10 || o[0] == 127 || o[0] >= 224 || (o[0] == 100 && (64...127).contains(o[1]))
                    || (o[0] == 169 && o[1] == 254) || (o[0] == 172 && (16...31).contains(o[1])) || (o[0] == 192 && o[1] == 168)
            }
            guard value.contains(":") else { return true }
            var addr = in6_addr()
            guard inet_pton(AF_INET6, value, &addr) == 1 else { return true }
            let b = withUnsafeBytes(of: addr) { Array($0) }
            if b.prefix(12) == Array(repeating: UInt8(0), count: 10) + [255, 255] { return isLocalAddress(b.suffix(4).map(String.init).joined(separator: ".")) }
            return (b.dropLast().allSatisfy({ $0 == 0 }) && b[15] <= 1) || b[0] & 0xfe == 0xfc || b[0] == 0xff || (b[0] == 0xfe && b[1] & 0xc0 == 0x80)
        }
    }
}

struct ClashObservation: Equatable, Sendable { let status: InternetStatus; let stalledDNSConnectionIDs: [String]; let activeConnectionCount: Int }

struct ClashTrafficEvidence: Sendable {
    private var downloads: [String: Int64] = [:], dnsDownloads: [String: Int64] = [:]
    private var duplicateDNSSince: TimeInterval?, total: Int64?, lastReply: TimeInterval?, hasSustainedDuplicateDNS = false, lastStalledDNSIDs: [String] = []
    private struct DNSDest: Hashable { let ip, port, network: String }

    mutating func reset() {
        downloads.removeAll(keepingCapacity: true); dnsDownloads.removeAll(keepingCapacity: true)
        duplicateDNSSince = nil; hasSustainedDuplicateDNS = false; lastStalledDNSIDs = []; total = nil; lastReply = nil
    }

    mutating func observeDetailed(_ snapshot: ClashConnections, now: TimeInterval) -> ClashObservation {
        if let total, snapshot.downloadTotal < total { reset() }
        let hadBaseline = total != nil, all = snapshot.connections ?? []
        var nextDown: [String: Int64] = [:], nextDNSDown: [String: Int64] = [:], dnsGroups: [DNSDest: [ClashConnections.Connection]] = [:]
        for c in all {
            if c.isInternetCandidate { if hadBaseline && c.download > (downloads[c.id] ?? 0) { lastReply = now }; nextDown[c.id] = c.download }
            if c.isDNSCandidate {
                dnsGroups[DNSDest(ip: c.metadata.destinationIP!.lowercased(), port: c.metadata.destinationPort, network: c.metadata.network.lowercased()), default: []].append(c)
                nextDNSDown[c.id] = c.download
            }
        }
        let stagnant = dnsGroups.values.filter { g in g.count >= 2 && !g.contains { c in dnsDownloads[c.id].map { c.download > $0 } ?? false } }.flatMap { $0.map(\.id) }.sorted()
        downloads = nextDown; dnsDownloads = nextDNSDown
        if !stagnant.isEmpty {
            let since = duplicateDNSSince ?? now; duplicateDNSSince = since
            hasSustainedDuplicateDNS = now >= since && (now - since) >= 3
            lastStalledDNSIDs = hasSustainedDuplicateDNS ? stagnant : []
        } else { duplicateDNSSince = nil; hasSustainedDuplicateDNS = false; lastStalledDNSIDs = [] }
        if hasSustainedDuplicateDNS { lastReply = nil }
        total = snapshot.downloadTotal
        return ClashObservation(status: status(now: now), stalledDNSConnectionIDs: lastStalledDNSIDs, activeConnectionCount: all.count)
    }

    mutating func observe(_ snapshot: ClashConnections, now: TimeInterval) -> InternetStatus { observeDetailed(snapshot, now: now).status }
    func status(now: TimeInterval) -> InternetStatus {
        hasSustainedDuplicateDNS ? .dnsStalled : (lastReply.map { now >= $0 && now - $0 < 30 } == true ? .online : .unknown)
    }
}

public enum ClashController {
    private static let maxResponseSize = 8 * 1024 * 1024

    public static func endpoints(overrideAddress: String = "") -> [ClashEndpoint] {
        var result: [ClashEndpoint] = []
        func add(_ ep: ClashEndpoint) {
            if case .unixSocket(let p) = ep, socketIdentity(p) == nil { return }
            if !result.contains(ep) { result.append(ep) }
        }
        if let custom = ClashEndpoint.parse(overrideAddress) { add(custom) }
        add(.unixSocket("/var/run/clash-verge-service/users/\(getuid())/verge-mihomo.sock"))
        let home = FileManager.default.homeDirectoryForCurrentUser
        for rel in ["Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/clash-verge.yaml", "Library/Application Support/mihomo-party/work/config.yaml", ".config/mihomo/config.yaml"] {
            guard let text = try? String(contentsOf: home.appendingPathComponent(rel), encoding: .utf8) else { continue }
            if let p = configuredSocket(in: text) { add(.unixSocket(p)) }
            if let http = configuredHTTPEndpoint(in: text) { add(http) }
        }
        return result
    }

    public static func configuredSocket(in text: String) -> String? {
        guard let v = yamlValue("external-controller-unix", in: text), v.hasPrefix("/"), !v.contains("\r"), !v.contains("\n") else { return nil }
        return v
    }

    public static func configuredHTTPEndpoint(in text: String) -> ClashEndpoint? {
        yamlValue("external-controller", in: text).flatMap { ClashEndpoint.parse($0, secret: yamlValue("secret", in: text)) }
    }

    private static func yamlValue(_ key: String, in text: String) -> String? {
        let prefix = "\(key):"
        guard let line = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).first(where: { $0.hasPrefix(prefix) }) else { return nil }
        let raw = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        if let m = raw.firstMatch(of: /^"(?:[^"\\]|\\.)*"/),
           let s = try? JSONDecoder().decode(String.self, from: Data(m.0.utf8)), !s.isEmpty { return s }
        if let m = raw.firstMatch(of: /^'((?:[^']|'')*)'/) {
            let s = m.1.replacingOccurrences(of: "''", with: "'"); return s.isEmpty ? nil : s
        }
        guard !raw.hasPrefix("\""), !raw.hasPrefix("'") else { return nil }
        let s = raw.components(separatedBy: " #")[0].trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? nil : s
    }

    private static func responseBody(_ data: Data, expectedStatus: String) throws -> Data {
        guard data.count <= maxResponseSize, let sep = data.range(of: Data("\r\n\r\n".utf8)),
              let headers = String(data: data[..<sep.lowerBound], encoding: .utf8),
              headers.components(separatedBy: "\r\n").first?.split(separator: " ").dropFirst().first.map(String.init) == expectedStatus,
              !headers.lowercased().contains("transfer-encoding:") else { throw URLError(.badServerResponse) }
        return Data(data[sep.upperBound...])
    }

    public static func readSnapshot(path: String, cancellation: CancellationSignal) throws -> ClashConnections {
        try JSONDecoder().decode(ClashConnections.self, from: responseBody(unixRequest(path: path, method: "GET", requestPath: "/connections", cancellation: cancellation), expectedStatus: "200"))
    }
    public static func closeConnections(path: String, cancellation: CancellationSignal) throws {
        _ = try responseBody(unixRequest(path: path, method: "DELETE", requestPath: "/connections", cancellation: cancellation), expectedStatus: "204")
    }
    public static func closeConnection(path: String, id: String, cancellation: CancellationSignal) throws {
        let safeID = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        _ = try responseBody(unixRequest(path: path, method: "DELETE", requestPath: "/connections/\(safeID)", cancellation: cancellation), expectedStatus: "204")
    }

    static func readSnapshot(endpoint: ClashEndpoint, cancellation: CancellationSignal) async throws -> ClashConnections {
        switch endpoint {
        case .unixSocket(let p): try await Task.detached(priority: .utility) { try readSnapshot(path: p, cancellation: cancellation) }.value
        case .http(let base, let secret): try JSONDecoder().decode(ClashConnections.self, from: await httpRequest(url: base.appendingPathComponent("connections"), method: "GET", secret: secret, expectedStatus: 200))
        }
    }

    static func closeConnections(endpoint: ClashEndpoint, ids: [String]?, cancellation: CancellationSignal) async throws {
        let targets = (ids?.isEmpty == false) ? ids! : [""]
        switch endpoint {
        case .unixSocket(let p):
            try await Task.detached(priority: .utility) {
                for id in targets { if id.isEmpty { try closeConnections(path: p, cancellation: cancellation) } else { try? closeConnection(path: p, id: id, cancellation: cancellation) } }
            }.value
        case .http(let base, let secret):
            let conn = base.appendingPathComponent("connections")
            for id in targets { _ = try? await httpRequest(url: id.isEmpty ? conn : conn.appendingPathComponent(id), method: "DELETE", secret: secret, expectedStatus: 204) }
        }
    }

    private static func httpRequest(url: URL, method: String, secret: String?, expectedStatus: Int) async throws -> Data {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false; cfg.timeoutIntervalForRequest = 3; cfg.timeoutIntervalForResource = 3
        cfg.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0]
        let session = URLSession(configuration: cfg); defer { session.invalidateAndCancel() }
        var req = URLRequest(url: url); req.httpMethod = method; req.cachePolicy = .reloadIgnoringLocalCacheData
        if let secret, !secret.isEmpty { req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization") }
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == expectedStatus, data.count <= maxResponseSize else { throw URLError(.badServerResponse) }
        return data
    }

    private static func unixRequest(path: String, method: String, requestPath: String, cancellation: CancellationSignal) throws -> Data {
        guard !cancellation.isCancelled() else { throw URLError(.cancelled) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var noSig: Int32 = 1, tv = timeval(tv_sec: 0, tv_usec: 200_000)
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)) == 0 else { throw URLError(.cannotConnectToHost) }
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX); addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let pathBytes = Array(path.utf8) + [0]
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { throw URLError(.badURL) }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: pathBytes) }
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard rc == 0 else { throw URLError(.cannotConnectToHost) }

        let deadline = ProcessInfo.processInfo.systemUptime + 3
        let req = Array("\(method) \(requestPath) HTTP/1.0\r\nHost: localhost\r\n\r\n".utf8)
        var sent = 0
        while sent < req.count {
            guard !cancellation.isCancelled() else { throw URLError(.cancelled) }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw URLError(.timedOut) }
            let n = req.withUnsafeBytes { send(fd, $0.baseAddress!.advanced(by: sent), req.count - sent, 0) }
            if n > 0 { sent += n } else if n < 0 && (errno == EAGAIN || errno == EINTR) { continue } else { throw URLError(.networkConnectionLost) }
        }
        var response = Data(), buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            guard !cancellation.isCancelled() else { throw URLError(.cancelled) }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw URLError(.timedOut) }
            let n = recv(fd, &buf, buf.count, 0)
            if n == 0 { return response }
            if n < 0 { if errno == EAGAIN || errno == EINTR { continue }; throw URLError(.networkConnectionLost) }
            guard response.count + n <= maxResponseSize else { throw URLError(.dataLengthExceedsMaximum) }
            response.append(contentsOf: buf.prefix(n))
        }
    }

    public static func socketIdentity(_ path: String) -> UInt64? {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK ? UInt64(info.st_ino) : nil
    }
}

@MainActor
public final class ClashConnectivityMonitor {
    public var onChange: ((InternetStatus, ClashConnectivityDiagnostics) -> Void)?
    public private(set) var status: InternetStatus = .unknown
    public private(set) var diagnostics = ClashConnectivityDiagnostics()

    private var evidence = ClashTrafficEvidence(), pollTask: Task<Void, Never>?, probeTask: Task<Void, Never>?
    private var request: CancellationSignal?, endpoints: [ClashEndpoint] = [], socketIdentity: UInt64?, overrideAddress = ""
    private var retryAt: TimeInterval = 0, lastProbeSuccessAt: TimeInterval?, nextProbeAt: TimeInterval = 0, lastDNSCloseAt: TimeInterval?
    private var networkAvailable = true, suspended = false, outageClosed = false
    private var consecutiveProbeFailures = 0, generation: UInt = 0, requestToken: UInt = 0

    public init() {}

    public func configure(overrideAddress: String) {
        let s = overrideAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard self.overrideAddress != s else { return }
        self.overrideAddress = s; endpoints = []; socketIdentity = nil; retryAt = 0; evidence.reset()
    }

    public func start() {
        guard pollTask == nil else { return }
        suspended = false
        pollTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                if !self.suspended { await self.sample() }
                let interval: Duration = self.suspended ? .seconds(5) : (self.status == .online ? .milliseconds(1500) : .seconds(1))
                do { try await Task.sleep(for: interval, tolerance: self.status == .online ? .milliseconds(400) : .milliseconds(200)) } catch { return }
            }
        }
    }

    public func stop() { pollTask?.cancel(); pollTask = nil; reset() }
    public func setSuspended(_ suspended: Bool) { self.suspended = suspended; if suspended { reset(networkAvailable: false) } }

    public func reset(networkAvailable: Bool? = nil) {
        generation &+= 1; requestToken &+= 1
        if let networkAvailable { self.networkAvailable = networkAvailable }
        request?.cancel(); request = nil; probeTask?.cancel(); probeTask = nil
        lastProbeSuccessAt = nil; nextProbeAt = 0; consecutiveProbeFailures = 0; retryAt = 0; evidence.reset()
        diagnostics.sourceDescription = self.networkAvailable ? "网络已变更，重新检测中…" : "当前无可用网络路径"
        publish(self.networkAvailable ? .unknown : .offline, forceNotify: true)
    }

    private func sample() async {
        guard pollTask != nil, networkAvailable, request == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if status != .clashUnavailable { publish(effectiveStatus(passive: evidence.status(now: now), now: now)) }
        guard now >= retryAt else { maybeRunActiveProbe(now: now); return }
        if endpoints.isEmpty { endpoints = ClashController.endpoints(overrideAddress: overrideAddress) }
        guard let ep = endpoints.first else { failed(); maybeRunActiveProbe(now: now); return }
        if case .unixSocket(let p) = ep { let id = ClashController.socketIdentity(p); if socketIdentity != id { evidence.reset(); socketIdentity = id } }
        let cancel = CancellationSignal(); requestToken &+= 1; let token = requestToken
        request = cancel
        let snapshot = try? await ClashController.readSnapshot(endpoint: ep, cancellation: cancel)
        guard requestToken == token, pollTask != nil else { return }
        request = nil
        let sampleNow = ProcessInfo.processInfo.systemUptime
        guard let snapshot else { failed(); maybeRunActiveProbe(now: sampleNow); return }

        let obs = evidence.observeDetailed(snapshot, now: sampleNow), passive = obs.status
        diagnostics.endpointDescription = ep.displayDescription
        if passive == .online {
            consecutiveProbeFailures = 0; probeTask?.cancel(); probeTask = nil; diagnostics.lastVerifiedAt = Date()
            diagnostics.sourceDescription = "Clash 代理流量确认（\(obs.activeConnectionCount) 条连接）"
        } else if passive == .dnsStalled {
            lastProbeSuccessAt = nil; diagnostics.sourceDescription = "检测到 \(obs.stalledDNSConnectionIDs.count) 条停滞的 DNS 连接"
        }
        if shouldClose(for: passive, fromSnapshot: true, now: sampleNow) { closeConnections(ep, ids: passive == .dnsStalled ? obs.stalledDNSConnectionIDs : nil) }
        let effective = effectiveStatus(passive: passive, now: sampleNow)
        if effective == .online && passive != .online { diagnostics.sourceDescription = "轻量探测确认 · Clash 活跃连接 \(obs.activeConnectionCount) 条" }
        else if effective == .unknown { diagnostics.sourceDescription = "Clash 已连接（\(obs.activeConnectionCount) 条连接），等待代理流量或主动探测" }
        publish(effective, forceNotify: true)
        if passive == .unknown { maybeRunActiveProbe(now: sampleNow) }
    }

    private func effectiveStatus(passive: InternetStatus, now: TimeInterval) -> InternetStatus {
        if passive == .dnsStalled || passive == .online { return passive }
        if let v = lastProbeSuccessAt, now >= v, now - v < 35 { return .online }
        return consecutiveProbeFailures >= 2 ? .offline : passive
    }

    private func maybeRunActiveProbe(now: TimeInterval) {
        guard pollTask != nil, networkAvailable, !suspended, probeTask == nil, now >= nextProbeAt else { return }
        let token = generation
        probeTask = Task { @MainActor [weak self] in
            let ok = await InternetConnectivityProbe.check(timeout: 4)
            guard let self, self.generation == token, self.pollTask != nil, self.networkAvailable else { return }
            self.probeTask = nil
            let finish = ProcessInfo.processInfo.systemUptime
            if ok {
                self.consecutiveProbeFailures = 0; self.lastProbeSuccessAt = finish; self.nextProbeAt = finish + 25; self.diagnostics.lastVerifiedAt = Date()
                self.diagnostics.sourceDescription = self.diagnostics.endpointDescription == nil ? "轻量探测确认（未检测到 Clash 控制器）" : "轻量连通性探测确认可达"
                self.publish(.online, forceNotify: true)
            } else {
                self.lastProbeSuccessAt = nil; self.consecutiveProbeFailures += 1; self.nextProbeAt = finish + (self.consecutiveProbeFailures >= 2 ? 10 : 2)
                if self.consecutiveProbeFailures >= 2 { self.diagnostics.sourceDescription = "连续 \(self.consecutiveProbeFailures) 次轻量探测失败"; self.publish(.offline, forceNotify: true) }
            }
        }
    }

    private func failed() {
        requestToken &+= 1; request?.cancel(); request = nil
        if !endpoints.isEmpty { endpoints.removeFirst() }
        socketIdentity = nil; evidence.reset(); diagnostics.endpointDescription = nil
        let now = ProcessInfo.processInfo.systemUptime; retryAt = now + (endpoints.isEmpty ? 5 : 1)
        let eff = effectiveStatus(passive: .clashUnavailable, now: now)
        if eff == .clashUnavailable { diagnostics.sourceDescription = "未连接到本地 Clash 控制器，使用轻量探测" }
        publish(eff, forceNotify: true)
    }

    private func shouldClose(for status: InternetStatus, fromSnapshot: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        if status == .dnsStalled {
            guard fromSnapshot, lastDNSCloseAt.map({ now < $0 || now - $0 >= 15 }) ?? true else { return false }
            lastDNSCloseAt = now; return true
        }
        if status == .online { outageClosed = false; lastDNSCloseAt = nil }
        guard status == .offline, !outageClosed else { return false }
        outageClosed = true; return true
    }

    private func publish(_ status: InternetStatus, forceNotify: Bool = false) {
        let changed = self.status != status; self.status = status
        if changed, shouldClose(for: status, fromSnapshot: false) { closeConnections(endpoints.first, ids: nil) }
        if changed || forceNotify { onChange?(status, diagnostics) }
    }

    private func closeConnections(_ endpoint: ClashEndpoint?, ids: [String]?) {
        let override = overrideAddress
        Task.detached(priority: .utility) {
            guard let target = endpoint ?? ClashController.endpoints(overrideAddress: override).first else { return }
            try? await ClashController.closeConnections(endpoint: target, ids: ids, cancellation: CancellationSignal())
        }
    }
}
