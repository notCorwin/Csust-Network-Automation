import Darwin
import Foundation
import HotspotCore
import Network
import Testing
@testable import NetworkAutoCore

@Suite("NetworkAutoCore")
struct NetworkAutoCoreTests {

    @Test("Usable IPv4 validation and deterministic primary address selection")
    func ipv4Selection() {
        for bad in ["127.0.0.1", "169.254.1.1", "198.18.0.1", "224.0.0.1"] { #expect(!usableIPv4(bad)) }
        #expect(usableIPv4("10.183.0.2"))
        let entries = [
            InterfaceIPv4Entry(interfaceName: "en0", ip: "169.254.10.2", isUpAndRunning: true),
            InterfaceIPv4Entry(interfaceName: "en0", ip: "10.183.1.1", isUpAndRunning: false),
            InterfaceIPv4Entry(interfaceName: "en0", ip: "10.183.1.2", isUpAndRunning: true),
            InterfaceIPv4Entry(interfaceName: "en0", ip: "10.183.1.99", isUpAndRunning: true),
            InterfaceIPv4Entry(interfaceName: "en1", ip: "192.168.1.5", isUpAndRunning: true)
        ]
        for _ in 0..<10 { #expect(selectPrimaryIPv4Addresses(from: entries) == ["en0": "10.183.1.2", "en1": "192.168.1.5"]) }
    }

    @Test("Config validation, portalPageURL derivation, and fingerprint")
    func configValidationAndPortalURL() {
        let cfg = AppConfig(username: "account", password: "p&密+?#")
        #expect(cfg.validationError() == nil && cfg.portalPageURL.absoluteString == "https://login.csust.edu.cn")
        var custom = cfg; custom.loginURLString = "http://portal.example.edu.cn:802/eportal/login"
        #expect(custom.portalPageURL.absoluteString == "http://portal.example.edu.cn")
        var badURL = cfg; badURL.loginURLString = "not-a-url"; #expect(badURL.validationError() != nil)
        var badClash = cfg; badClash.clashControllerAddress = "invalid"; #expect(badClash.validationError() != nil)
        var goodClash = cfg; goodClash.clashControllerAddress = "http://127.0.0.1:9097"; #expect(goodClash.validationError() == nil)
        var changed = cfg; changed.password = "different"; #expect(configFingerprint(cfg) != configFingerprint(changed))
    }

    @Test("Dr.COM response parsing")
    func responseParsing() {
        #expect(parseResponse(#"dr1003({"result":1});"#) == .online)
        #expect(parseResponse(#"dr1003({"msg":"密码错误"});"#) == .credentials)
        #expect(parseResponse(#"dr1003({"msg":"10.183.0.2 已经在线！"});"#) == .online)
        #expect(parseResponse("Dr.COMWebLoginID_3.htm") == .online)
        if case .retry = parseResponse("认证超时") {} else { Issue.record("Expected retry on timeout") }
    }

    @Test("Query encoding escapes + as %2B and handles special password characters")
    func queryEncodingEscapesPlus() {
        let req = LoginService.makeRequest(
            url: URL(string: "https://login.csust.edu.cn:802/eportal/portal/login")!,
            parameters: [("user_account", ",0,20240001"), ("user_password", "a+b&c=d#e?f 密")],
            referer: "https://login.csust.edu.cn:802/"
        )
        let query = req?.url?.query ?? ""
        #expect(query.contains("user_password=a%2Bb%26c%3Dd%23e%3Ff%20%E5%AF%86") && !query.contains("+"))
    }

    @Test("HTTP login over direct and system proxy routes", arguments: [false, true])
    func httpLogin(proxy: Bool) async throws {
        let queue = DispatchQueue(label: "com.nowaywastaken.networkauto.test-server"), listener = try NWListener(using: .tcp, on: .any)
        let ready = AsyncGate(), requestDone = AsyncGate(), captured = LockedBox("")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.open() } }
        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, _, _ in
                if let data, let text = String(data: data, encoding: .utf8) { captured.set(text) }
                let body = Data(#"{"result":1}"#.utf8)
                let hdr = Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
                conn.send(content: hdr + body, completion: .contentProcessed { _ in requestDone.open(); conn.cancel() })
            }
        }
        listener.start(queue: queue); defer { listener.cancel() }
        #expect(await ready.wait(timeout: .seconds(3)))
        let port = listener.port!.rawValue
        let result = await LoginService.login(
            config: AppConfig(username: "account", password: "p&密+?#"), ip: "10.183.0.2", stillConnected: { true },
            serverURL: URL(string: proxy ? "http://127.0.0.1:9/login" : "http://127.0.0.1:\(port)/login")!,
            systemProxy: proxy ? URL(string: "http://127.0.0.1:\(port)")! : nil, timeout: 3
        )
        #expect(result.0 == .online)
        #expect(await requestDone.wait(timeout: .seconds(3)))
        let raw = captured.get()
        #expect(raw.contains("user_password=p%26%E5%AF%86%2B%3F%23") && raw.contains("wlan_user_ip=10.183.0.2") && !raw.contains("p&密+?#"))
    }

    @Test("AppStore migrates plaintext config into SecretStore and strips password from UserDefaults")
    func storeMigrationAndSecretStore() async throws {
        try await withTempEnv("test") { paths, defaults in
            try FileManager.default.createDirectory(at: paths.data, withIntermediateDirectories: true)
            try Data(#"{"username":"migrated-account","password":"migrated-secret","timeout_secs":15}"#.utf8).write(to: paths.legacyConfig)
            var legacyState = AppState(); legacyState.phase = .online; legacyState.checking = true
            try JSONEncoder().encode(legacyState).write(to: paths.legacyState)

            let secrets = InMemorySecretStore(), store = AppStore(defaults: defaults, paths: paths, secretStore: secrets)
            let loaded = try store.config().get()
            #expect(loaded.username == "migrated-account" && loaded.password == "migrated-secret")
            #expect(try secrets.loadPassword() == "migrated-secret")
            #expect(!FileManager.default.fileExists(atPath: paths.legacyConfig.path) && defaults.data(forKey: "config.v1") == nil)
            let v2 = defaults.data(forKey: "config.v2")
            #expect(v2 != nil && !String(decoding: v2!, as: UTF8.self).contains("migrated-secret"))
            let reloaded = AppStore(defaults: defaults, paths: paths, secretStore: secrets)
            #expect(try reloaded.config().get() == loaded)
            store.saveState(legacyState)
            var expected = legacyState; expected.checking = false
            #expect(reloaded.loadState() == expected)
        }
    }

    @Test("AppInstanceLock prevents duplicate instances")
    func instanceLock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("csust-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let lockPath = root.appendingPathComponent("run.lock")
        do {
            let first = try AppInstanceLock(path: lockPath)
            #expect((fcntl(first.descriptor, F_GETFD) & FD_CLOEXEC) != 0)
            #expect(throws: AppInstanceLockError.alreadyRunning) { _ = try AppInstanceLock(path: lockPath) }
            _ = first
        }
        try? FileManager.default.removeItem(at: lockPath)
        _ = try AppInstanceLock(path: lockPath)
    }

    @Test("Wi-Fi and personal hotspot policies")
    func wifiAndHotspotPolicies() {
        let disc = WiFiNetwork(interfaceName: "en0", ssid: nil, bssid: nil, ip: nil)
        let hotspot = WiFiNetwork(interfaceName: "en0", ssid: "Phone", bssid: "bb", ip: "192.0.2.2")
        let campus = WiFiNetwork(interfaceName: "en0", ssid: AppConstants.defaultCampusSSID, bssid: "aa", ip: "10.183.0.2")

        #expect(selectNetwork([WiFiNetwork(interfaceName: "en0", ssid: "other", bssid: nil, ip: "10.183.0.2"), WiFiNetwork(interfaceName: "en1", ssid: AppConstants.defaultCampusSSID, bssid: nil, ip: "192.0.2.1")])?.interfaceName == "en1")
        #expect(personalHotspotStatus(networks: [hotspot], permissionAuthorized: true, ownedSSID: "Phone", ownedBSSID: "bb", sleeping: false, controlIssue: nil, phase: .disabled) == "已连接")
        #expect(personalHotspotStatus(networks: [disc], permissionAuthorized: true, ownedSSID: nil, ownedBSSID: nil, sleeping: false, controlIssue: nil, phase: .disabled) == "未连接")
        #expect(personalHotspotStatus(networks: [hotspot], permissionAuthorized: true, ownedSSID: nil, ownedBSSID: nil, sleeping: false, controlIssue: nil, phase: .disabled, recognizedHotspot: true) == "已连接")
        #expect(hotspotRecognition(profile: nil, cachedMatch: false, pathExpensive: true) == true && hotspotRecognition(profile: false, cachedMatch: true, pathExpensive: true) == false)
        #expect(maySelectCampus(networks: [disc], permissionAuthorized: true, ownedHotspotSSID: nil) && maySelectCampus(networks: [hotspot], permissionAuthorized: true, ownedHotspotSSID: "Phone") && !maySelectCampus(networks: [hotspot], permissionAuthorized: true, ownedHotspotSSID: nil))

        var state = AppState(); state.network = campus.key; state.phase = .credentials; state.checking = false
        #expect(shouldFallbackForAuthentication(state, campus: campus))
        state.checking = true; #expect(!shouldFallbackForAuthentication(state, campus: campus))
        #expect(fallbackCooldownSeconds(consecutiveFallbacks: 1) == 120 && fallbackCooldownSeconds(consecutiveFallbacks: 4) == 600)
        #expect(!campusCandidateEligible(rssi: -82, replacingHotspot: true) && campusCandidateEligible(rssi: -68, replacingHotspot: true) && campusCandidateEligible(rssi: -82, replacingHotspot: false))
    }

    @Test("AutoLoginEngine preserves manual flag when checkNow arrives mid-cycle")
    func manualCheckNotLostWhileRunning() async throws {
        try await withTempEnv("manual") { paths, defaults in
            let store = AppStore(defaults: defaults, paths: paths, secretStore: InMemorySecretStore())
            try store.saveConfig(AppConfig(username: "u", password: "p"))
            let snapshot = EngineSnapshot()
            snapshot.update(networks: [WiFiNetwork(interfaceName: "en0", ssid: AppConstants.defaultCampusSSID, bssid: "aa", ip: "10.183.0.2")], permissionAuthorized: true)
            let calls = LockedBox(0), firstEntered = AsyncGate(), secondDone = AsyncGate(), allowFirst = AsyncGate()
            let engine = AutoLoginEngine(store: store, snapshot: snapshot, retryDelays: [], authenticate: { _, _, _ in
                if calls.modify({ $0 += 1; return $0 }) == 1 { firstEntered.open(); _ = await allowFirst.wait(timeout: .seconds(3)); return (.credentials, "direct") }
                return (.online, "direct")
            }, onUpdate: { s, _, _ in if !s.checking && s.phase == .online { secondDone.open() } })
            await engine.start()
            #expect(await firstEntered.wait(timeout: .seconds(3)))
            await engine.checkNow(); allowFirst.open()
            #expect(await secondDone.wait(timeout: .seconds(3)))
            #expect(calls.get() == 2)
            await engine.stop()
        }
    }

    @Test("AutoLoginEngine waits for usable IPv4 and backs off retries")
    func engineWaitsForIPv4AndBacksOff() async throws {
        try await withTempEnv("ipwait") { paths, defaults in
            let store = AppStore(defaults: defaults, paths: paths, secretStore: InMemorySecretStore())
            try store.saveConfig(AppConfig(username: "u", password: "p"))
            let snapshot = EngineSnapshot()
            snapshot.update(networks: [WiFiNetwork(interfaceName: "en0", ssid: AppConstants.defaultCampusSSID, bssid: "aa", ip: nil)], permissionAuthorized: true)
            let authedIP = LockedBox(""), observed = LockedBox(AppState()), waitingDone = AsyncGate(), retriesDone = AsyncGate()
            let engine = AutoLoginEngine(store: store, snapshot: snapshot, retryDelays: [0.05, 0.05], ipWaitTimeout: 0.2,
                authenticate: { _, ip, _ in authedIP.set(ip); return (.retry("temporary"), "direct") },
                onUpdate: { s, _, _ in
                    observed.set(s)
                    if !s.checking && s.phase == .waitingIP { waitingDone.open() }
                    if !s.checking && s.phase == .retry && s.attempt >= 3 { retriesDone.open() }
                }
            )
            await engine.start()
            #expect(await waitingDone.wait(timeout: .seconds(3)))
            #expect(authedIP.get().isEmpty && observed.get().phase == .waitingIP)
            let started = ContinuousClock.now
            snapshot.update(networks: [WiFiNetwork(interfaceName: "en0", ssid: AppConstants.defaultCampusSSID, bssid: "aa", ip: "10.183.0.2")], permissionAuthorized: true)
            await engine.request()
            #expect(await retriesDone.wait(timeout: .seconds(3)))
            #expect(authedIP.get() == "10.183.0.2" && observed.get().attempt == 3 && ContinuousClock.now - started >= .milliseconds(80))
            await engine.stop()
        }
    }

    @Test("Clash traffic evidence, healthy DoH pool immunity, and surgical DNS stall IDs")
    func clashTrafficEvidenceAndDNSStall() {
        func dns(_ id: String, _ d: Int64) -> ClashConnections.Connection {
            .init(id: id, metadata: .init(host: "", destinationPort: "443", network: "tcp", type: "Inner", destinationIP: "223.5.5.5"), download: d, upload: 1500, chains: ["DIRECT"])
        }
        let net = ClashConnections.Connection(id: "internet", metadata: .init(host: "example.com", destinationPort: "443", network: "tcp", type: "Tun", destinationIP: "198.18.0.1"), download: 1, upload: 10, chains: ["node"])
        var ev = ClashTrafficEvidence()
        #expect(ev.observe(.init(downloadTotal: 100, connections: [dns("d1", 1000), dns("d2", 1000), net]), now: 0) == .unknown)
        #expect(ev.observe(.init(downloadTotal: 500, connections: [dns("d1", 1200), dns("d2", 1000), net]), now: 2) == .unknown)
        #expect(ev.observe(.init(downloadTotal: 900, connections: [dns("d1", 1400), dns("d2", 1100), net]), now: 5) == .unknown)
        let obs1 = ev.observeDetailed(.init(downloadTotal: 900, connections: [dns("d1", 1400), dns("d2", 1100), net]), now: 6)
        let obs2 = ev.observeDetailed(.init(downloadTotal: 900, connections: [dns("d1", 1400), dns("d2", 1100), net]), now: 9)
        #expect(obs1.status == .unknown && obs2.status == .dnsStalled && obs2.stalledDNSConnectionIDs == ["d1", "d2"])
    }

    @Test("Clash YAML config parsing handles quotes, comments, CRLF, and HTTP controller")
    func clashYAMLConfigParsing() {
        #expect(ClashController.configuredSocket(in: "external-controller-unix: '/tmp/clash.sock' # comment\r\n") == "/tmp/clash.sock")
        #expect(ClashController.configuredSocket(in: "external-controller-unix: \"/tmp/clash.sock\" # comment\n") == "/tmp/clash.sock")
        #expect(ClashController.configuredSocket(in: "external-controller-unix: ''\n") == nil)
        #expect(ClashController.configuredSocket(in: "  external-controller-unix: /tmp/nested.sock\n") == nil)
        #expect(ClashController.configuredHTTPEndpoint(in: "external-controller: 127.0.0.1:9097 # api\nsecret: \"my-secret\" # token\n") == .http(URL(string: "http://127.0.0.1:9097")!, secret: "my-secret"))
    }

    @Test("Clash Unix socket IPC supports GET, surgical DELETE /connections/{id}, and DELETE /connections")
    func clashUnixSocketIPC() throws {
        let path = "/tmp/csust-ipc-\(UUID().uuidString).sock", listener = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listener >= 0); defer { close(listener); unlink(path) }
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX); addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        #expect(bound == 0 && listen(listener, 3) == 0)

        let finished = DispatchSemaphore(value: 0), seen = LockedBox([String]())
        DispatchQueue.global(qos: .utility).async {
            defer { finished.signal() }
            for _ in 0..<3 {
                let client = accept(listener, nil, nil); guard client >= 0 else { return }; defer { close(client) }
                var bytes = [UInt8](repeating: 0, count: 4096); let count = recv(client, &bytes, bytes.count, 0); guard count > 0 else { return }
                let firstLine = String(decoding: bytes.prefix(count), as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
                seen.modify { $0.append(firstLine) }
                let resp = Array((firstLine.hasPrefix("GET ") ? "HTTP/1.0 200 OK\r\n\r\n{\"downloadTotal\":3,\"connections\":null}" : "HTTP/1.0 204 No Content\r\n\r\n").utf8)
                resp.withUnsafeBytes { _ = send(client, $0.baseAddress!, resp.count, 0) }
            }
        }
        let snapshot = try ClashController.readSnapshot(path: path, cancellation: CancellationSignal())
        #expect(snapshot.downloadTotal == 3 && snapshot.connections == nil)
        try ClashController.closeConnection(path: path, id: "dns-42", cancellation: CancellationSignal())
        try ClashController.closeConnections(path: path, cancellation: CancellationSignal())
        #expect(finished.wait(timeout: .now() + 3) == .success)
        #expect(seen.get() == ["GET /connections HTTP/1.0", "DELETE /connections/dns-42 HTTP/1.0", "DELETE /connections HTTP/1.0"])
    }
}

private func withTempEnv(_ tag: String, _ body: (AppPaths, UserDefaults) async throws -> Void) async throws {
    let id = UUID().uuidString, root = FileManager.default.temporaryDirectory.appendingPathComponent("csust-\(tag)-\(id)"), data = root.appendingPathComponent("data", isDirectory: true)
    let paths = AppPaths(data: data, legacyConfig: data.appendingPathComponent("config.json"), legacyState: data.appendingPathComponent("state.json"), logs: root.appendingPathComponent("logs", isDirectory: true))
    let suite = "csust-\(tag)-\(id)", defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
    try await body(paths, defaults)
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock(); private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
    @discardableResult func modify<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
}

private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock(); private var opened = false, waiters: [CheckedContinuation<Void, Never>] = []
    func open() {
        let pending = lock.withLock { guard !opened else { return [CheckedContinuation<Void, Never>]() }; opened = true; defer { waiters.removeAll() }; return waiters }
        pending.forEach { $0.resume() }
    }
    func wait(timeout: Duration) async -> Bool {
        if lock.withLock({ opened }) { return true }
        return await withTaskGroup(of: Bool.self) { g in
            g.addTask {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    if self.lock.withLock({ if self.opened { return true }; self.waiters.append(c); return false }) { c.resume() }
                }; return true
            }
            g.addTask { try? await Task.sleep(for: timeout); return false }
            let first = await g.next() ?? false; g.cancelAll(); return first
        }
    }
}
