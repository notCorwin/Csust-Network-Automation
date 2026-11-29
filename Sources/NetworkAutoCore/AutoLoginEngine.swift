import Foundation

public actor AutoLoginEngine {
    public typealias AuthenticateClosure = @Sendable (AppConfig, String, @escaping @Sendable () -> Bool) async -> (AuthOutcome, String)
    public typealias UpdateClosure = @Sendable (AppState, Bool, UInt64) -> Void
    private static let credentialsMsg = "认证信息被拒绝，请在设置中修改账号密码，或打开校园网登录页查看。"

    private let store: AppStore, snapshot: EngineSnapshot, authenticate: AuthenticateClosure
    private let retryDelays: [TimeInterval], ipWaitTimeout: TimeInterval, onUpdate: UpdateClosure?
    public let logger: LogStore

    private var state: AppState, stopped = false, running = false, pending = false, pendingManual = false
    private var workerTask: Task<Void, Never>?, authenticatedGeneration: UInt64?, stateGeneration: UInt64?
    private var lastLoggedPhase: AuthPhase = .idle, lastLoggedDetail = "", lastLoggedAt: Int64 = 0

    public init(
        store: AppStore, logger: LogStore? = nil, snapshot: EngineSnapshot,
        retryDelays: [TimeInterval] = [1.0, 2.0], ipWaitTimeout: TimeInterval = 5.0,
        authenticate: @escaping AuthenticateClosure = { await LoginService.login(config: $0, ip: $1, stillConnected: $2) },
        onUpdate: UpdateClosure? = nil
    ) {
        self.store = store; self.logger = logger ?? LogStore(paths: store.paths); self.snapshot = snapshot
        self.retryDelays = retryDelays; self.ipWaitTimeout = ipWaitTimeout; self.authenticate = authenticate
        self.state = store.loadState(); self.onUpdate = onUpdate
    }

    public func start() { enqueue(manual: false) }
    public func request() { enqueue(manual: false) }
    public func checkNow() { enqueue(manual: true) }
    public func stop() { stopped = true; pending = false; pendingManual = false; workerTask?.cancel(); workerTask = nil }

    private func enqueue(manual: Bool) {
        guard !stopped else { return }
        pending = true; if manual { pendingManual = true }
        guard !running else { return }
        running = true
        workerTask = Task {
            defer { running = false; workerTask = nil }
            while !stopped && !Task.isCancelled && pending {
                let isManual = pendingManual; pending = false; pendingManual = false
                await runCycle(manual: isManual)
            }
        }
    }

    private func runCycle(manual: Bool) async {
        let gen = snapshot.read().generation
        if stateGeneration != gen { state.attempt = 0 }
        stateGeneration = gen; state.checking = true; state.checkedAt = Int64(Date().timeIntervalSince1970)
        publish(shouldNotify: false)
        defer { state.checking = false; store.saveState(state); publish(shouldNotify: false) }

        if manual { state.credentialsBlocked = false; state.failureSince = nil; state.notified = false; state.attempt = 0 }
        var useInternetEvidence = !manual

        while !stopped && !Task.isCancelled {
            let current = snapshot.read()
            if stateGeneration != current.generation { stateGeneration = current.generation; state.attempt = 0 }
            guard current.permissionAuthorized else {
                resetLink(); record(.permission, "需要定位权限才能读取 Wi‑Fi 名称，请在系统设置中允许本 App。"); return
            }
            let campusSSID = (try? store.config().get().trimmedSSID) ?? AppConstants.defaultCampusSSID
            guard let network = selectNetwork(current.networks, campusSSID: campusSSID) else {
                resetLink(); record(.outside, "未连接校园网（\(campusSSID)），等待网络变化。"); return
            }
            guard let usableIP = await waitForCampusIPv4(initial: network, campusSSID: campusSSID) else {
                let latest = snapshot.read()
                guard !stopped, !Task.isCancelled, latest.permissionAuthorized,
                      let stillCampus = selectNetwork(latest.networks, campusSSID: campusSSID) else { continue }
                state.network = stillCampus.key; state.route = ""; record(.waitingIP, "已连接校园 Wi‑Fi，等待分配 IPv4 地址…"); return
            }
            let key = (selectNetwork(snapshot.read().networks, campusSSID: campusSSID) ?? network).key
            if state.network != key { state.network = key; state.attempt = 0; state.failureSince = nil; state.notified = false; useInternetEvidence = !manual }

            let curGen = snapshot.read().generation; stateGeneration = curGen
            let stillConnected: @Sendable () -> Bool = { [snapshot] in
                guard !Task.isCancelled else { return false }
                let s = snapshot.read()
                return s.permissionAuthorized && s.generation == curGen && selectNetwork(s.networks, campusSSID: campusSSID)?.key == key
            }
            if useInternetEvidence {
                if authenticatedGeneration == curGen && snapshot.read().internetConnected && stillConnected() { state.attempt = 0; record(.online, "互联网连接正常。"); return }
                useInternetEvidence = false
            }
            guard stillConnected() else { continue }

            let config: AppConfig
            switch store.effectiveConfig() {
            case .failure(let err): state.route = ""; record(.configError, err.message); return
            case .success(let value): config = value
            }
            let fp = configFingerprint(config)
            if state.configKey != fp { state.configKey = fp; state.credentialsBlocked = false; state.failureSince = nil; state.notified = false; state.attempt = 0 }
            if state.credentialsBlocked { record(.credentials, Self.credentialsMsg); return }

            state.attempt = state.attempt == .max ? .max : state.attempt + 1
            let confirming = authenticatedGeneration == curGen && state.phase == .online
            if !confirming { state.phase = .loggingIn }
            state.detail = confirming ? "正在确认校园网会话…" : "正在登录校园网…"
            publish(shouldNotify: false)

            let (outcome, route) = await authenticate(config, usableIP, stillConnected)
            guard !stopped, !Task.isCancelled else { return }
            guard stillConnected() else { continue }
            state.route = route
            switch outcome {
            case .online: authenticatedGeneration = curGen; state.attempt = 0; record(.online, confirming ? "校园网会话有效。" : "登录成功或已经在线。"); return
            case .credentials: state.credentialsBlocked = true; record(.credentials, Self.credentialsMsg); return
            case .retry(let detail):
                record(.retry, detail)
                if state.attempt >= 3 { return }
                let idx = Int(state.attempt) - 1
                if idx >= 0, idx < retryDelays.count {
                    await pollUntil(timeout: retryDelays[idx], stepMs: 50) { !stillConnected() }
                }
            case .networkChanged: record(.retry, "网络已变化，重新检查。")
            }
        }
    }

    private func resetLink() { state.network = ""; state.route = ""; state.attempt = 0 }

    private func waitForCampusIPv4(initial: WiFiNetwork, campusSSID: String) async -> String? {
        if let ip = initial.ip, usableIPv4(ip) { return ip }
        var found: String?
        await pollUntil(timeout: ipWaitTimeout, stepMs: 100) {
            let cur = snapshot.read()
            guard cur.permissionAuthorized, let campus = selectNetwork(cur.networks, campusSSID: campusSSID) else { return true }
            if let ip = campus.ip, usableIPv4(ip) { found = ip; return true }
            return false
        }
        return found
    }

    private func pollUntil(timeout: TimeInterval, stepMs: Int, stopWhen: () -> Bool) async {
        guard timeout > 0 else { return }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeout * 1000)))
        while !stopped && !Task.isCancelled && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(stepMs))
            if stopWhen() { return }
        }
    }

    private func record(_ phase: AuthPhase, _ detail: String) {
        let now = Int64(Date().timeIntervalSince1970), oldNotified = state.notified
        let changed = state.transition(phase: phase, detail: detail, now: now), shouldNotify = !oldNotified && state.notified
        if changed && (phase != lastLoggedPhase || detail != lastLoggedDetail || now - lastLoggedAt >= 60) {
            lastLoggedPhase = phase; lastLoggedDetail = detail; lastLoggedAt = now; logger.append(state: state)
        }
        if changed || shouldNotify { store.saveState(state); publish(shouldNotify: shouldNotify) }
    }

    private func publish(shouldNotify: Bool) { onUpdate?(state, shouldNotify, stateGeneration ?? snapshot.read().generation) }
}
