import Foundation

public actor AutoLoginEngine {
    public typealias AuthenticateClosure = @Sendable (AppConfig, String, @escaping @Sendable () -> Bool) async -> (AuthOutcome, String)
    public typealias UpdateClosure = @Sendable (AppState, UpdateContext) -> Void

    public struct UpdateContext: Equatable, Sendable {
        fileprivate let networkGeneration: UInt64
        fileprivate let credentialRevision: UInt64?

        public func isCurrent(snapshot: EngineSnapshot, store: AppStore) -> Bool {
            guard snapshot.read().generation == networkGeneration else { return false }
            return credentialRevision.map { store.isCurrentAuthenticationConfig($0) } ?? true
        }
    }

    private struct CampusSession {
        let generation: UInt64
        let network: WiFiNetwork
        let credentialRevision: UInt64
        let expiresAt: ContinuousClock.Instant
    }

    private static let sessionLifetime: Duration = .seconds(60)
    private static let credentialsMsg = "认证信息被拒绝，请在设置中修改账号密码，或打开校园网登录页查看。"

    private let store: AppStore, snapshot: EngineSnapshot, authenticate: AuthenticateClosure
    private let retryDelays: [TimeInterval], ipWaitTimeout: TimeInterval, onUpdate: UpdateClosure?
    public let logger: LogStore

    private var state: AppState, savedState: AppState
    private var stateGeneration: UInt64?, stateCredentialRevision: UInt64?, session: CampusSession?
    private var publishedState: (state: AppState, context: UpdateContext)?
    private var stopped = false, pending = false, pendingManual = false
    private var workerTask: Task<Void, Never>?
    private var lastLoggedPhase: AuthPhase = .idle, lastLoggedDetail = "", lastLoggedAt: Int64 = 0

    public init(
        store: AppStore, logger: LogStore? = nil, snapshot: EngineSnapshot,
        retryDelays: [TimeInterval] = [1.0, 2.0], ipWaitTimeout: TimeInterval = 5.0,
        authenticate: @escaping AuthenticateClosure = { await LoginService.login(config: $0, ip: $1, stillConnected: $2) },
        onUpdate: UpdateClosure? = nil
    ) {
        self.store = store
        self.logger = logger ?? LogStore(paths: store.paths)
        self.snapshot = snapshot
        self.retryDelays = retryDelays
        self.ipWaitTimeout = ipWaitTimeout
        self.authenticate = authenticate
        self.onUpdate = onUpdate
        let loaded = store.loadState()
        state = loaded
        savedState = loaded
    }

    public func start() { enqueue(manual: false) }
    public func request() { enqueue(manual: false) }
    public func checkNow() { enqueue(manual: true) }

    public func stop() {
        stopped = true
        pending = false
        pendingManual = false
        workerTask?.cancel()
    }

    private func enqueue(manual: Bool) {
        guard !stopped else { return }
        pending = true
        pendingManual = pendingManual || manual
        guard workerTask == nil else { return }

        workerTask = Task {
            defer { workerTask = nil }
            while !stopped && !Task.isCancelled && pending {
                let isManual = pendingManual
                pending = false
                pendingManual = false
                await runCycle(manual: isManual)
            }
        }
    }

    private func runCycle(manual: Bool) async {
        if manual {
            session = nil
            state.credentialsBlocked = false
            state.attempt = 0
        }
        defer { finishCycle() }

        while !stopped && !Task.isCancelled {
            let current = snapshot.read()
            let generationChanged = stateGeneration != current.generation
            if generationChanged {
                stateGeneration = current.generation
                session = nil
                state.route = ""
                state.attempt = 0
                state.checking = false
            }
            guard current.permissionAuthorized else {
                resetLink()
                record(.permission, "需要定位权限才能读取 Wi‑Fi 名称，请在系统设置中允许本 App。")
                return
            }
            guard let network = selectNetwork(current.networks) else {
                resetLink()
                record(.outside, "未连接校园网（\(AppConstants.defaultCampusSSID)），等待网络变化。")
                return
            }
            state.network = network.key
            guard let ip = network.ip, usableIPv4(ip) else {
                if !generationChanged && !manual && state.phase == .waitingIP && !state.checking { return }
                state.checking = true
                record(.waitingIP, "已连接校园 Wi‑Fi，等待分配 IPv4 地址…")
                await pollUntil(timeout: ipWaitTimeout, stepMs: 100) { snapshot.read().generation != current.generation }
                if snapshot.read().generation != current.generation { continue }
                return
            }

            let credentials = store.authenticationConfig()
            let revision = credentials.revision
            let config: AppConfig
            switch credentials.config {
            case .failure(let error):
                stateCredentialRevision = revision
                state.route = ""
                record(.configError, error.message)
                return
            case .success(let value):
                config = value
            }

            let matchingSession = session.flatMap { cached in
                cached.generation == current.generation && cached.network == network && cached.credentialRevision == revision
                    ? cached : nil
            }
            if let matchingSession, ContinuousClock.now < matchingSession.expiresAt { return }

            if stateCredentialRevision != revision {
                let fingerprint = configFingerprint(config)
                if stateCredentialRevision != nil || state.configKey != fingerprint {
                    state.configKey = fingerprint
                    state.credentialsBlocked = false
                    state.attempt = 0
                    state.route = ""
                }
                stateCredentialRevision = revision
            }
            if state.credentialsBlocked {
                record(.credentials, Self.credentialsMsg)
                return
            }

            let generation = current.generation
            let context = UpdateContext(networkGeneration: generation, credentialRevision: revision)
            let stillConnected: @Sendable () -> Bool = { [snapshot, store] in
                !Task.isCancelled && context.isCurrent(snapshot: snapshot, store: store)
            }
            guard stillConnected() else { continue }

            state.attempt = state.attempt == .max ? .max : state.attempt + 1
            state.checking = true
            let confirming = matchingSession != nil && state.phase == .online
            if !confirming { state.phase = .loggingIn }
            state.detail = confirming ? "正在确认校园网会话…" : "正在登录校园网…"
            publish()

            let (outcome, route) = await authenticate(config, ip, stillConnected)
            guard !stopped, !Task.isCancelled else { return }
            if !stillConnected() {
                if pending { return }
                continue
            }
            state.route = route
            switch outcome {
            case .online:
                session = CampusSession(generation: generation, network: network, credentialRevision: revision,
                                        expiresAt: .now.advanced(by: Self.sessionLifetime))
                state.attempt = 0
                state.checking = false
                record(.online, confirming ? "校园网会话有效。" : "登录成功或已经在线。")
                return
            case .credentials:
                session = nil
                state.credentialsBlocked = true
                state.checking = false
                record(.credentials, Self.credentialsMsg)
                return
            case .retry(let detail):
                session = nil
                if state.attempt >= 3 { state.checking = false }
                record(.retry, detail)
                if state.attempt >= 3 { return }
                let delayIndex = Int(state.attempt) - 1
                if retryDelays.indices.contains(delayIndex) {
                    await pollUntil(timeout: retryDelays[delayIndex], stepMs: 50) { !stillConnected() }
                }
            case .networkChanged:
                session = nil
                state.checking = false
                record(.retry, "网络已变化，将重新检查。")
                return
            }
        }
    }

    private func resetLink() {
        state.network = ""
        state.route = ""
        state.attempt = 0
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
        let now = Int64(Date().timeIntervalSince1970)
        let changed = state.transition(phase: phase, detail: detail, now: now)
        guard currentUpdateContext() != nil else { return }
        if changed && (phase != lastLoggedPhase || detail != lastLoggedDetail || now - lastLoggedAt >= 60) {
            lastLoggedPhase = phase
            lastLoggedDetail = detail
            lastLoggedAt = now
            logger.append(state: state)
        }
        publish()
    }

    private func finishCycle() {
        state.checking = false
        guard currentUpdateContext() != nil else { return }
        if state != savedState {
            store.saveState(state)
            savedState = state
        }
        publish()
    }

    private func publish() {
        guard let context = currentUpdateContext() else { return }
        guard publishedState?.state != state || publishedState?.context != context else { return }
        publishedState = (state, context)
        onUpdate?(state, context)
    }

    private func currentUpdateContext() -> UpdateContext? {
        guard let generation = stateGeneration, !stopped else { return nil }
        let revision: UInt64?
        switch state.phase {
        case .loggingIn, .online, .retry, .credentials, .configError:
            revision = stateCredentialRevision
        default:
            revision = nil
        }
        let context = UpdateContext(networkGeneration: generation, credentialRevision: revision)
        return context.isCurrent(snapshot: snapshot, store: store) ? context : nil
    }
}
