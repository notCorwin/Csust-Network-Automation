import Foundation

public actor AutoLoginEngine {
    public typealias AuthenticateClosure = @Sendable (AppConfig, String, @escaping @Sendable () -> Bool) async -> (AuthOutcome, String)
    public typealias UpdateClosure = @Sendable (AppState, UpdateContext) -> Void
    private typealias AuthenticateWithCredentials = @Sendable (
        AppConfig, CampusCredentials, String, @escaping @Sendable () -> Bool
    ) async -> (AuthOutcome, String)

    public struct UpdateContext: Equatable, Sendable {
        fileprivate let networkGeneration: UInt64
        fileprivate let credentialRevision: UInt64?

        public func isCurrent(snapshot: EngineSnapshot, store: AppStore) -> Bool {
            guard snapshot.read().generation == networkGeneration else { return false }
            return credentialRevision.map { store.isCurrentAuthenticationConfig($0) } ?? true
        }
    }

    private let store: AppStore, snapshot: EngineSnapshot, authenticate: AuthenticateWithCredentials
    private let retryDelays: [TimeInterval], ipWaitTimeout: TimeInterval, onUpdate: UpdateClosure?
    public let logger: LogStore

    private var authentication: CampusAuthentication
    private var savedState: AppState
    private var state: AppState { authentication.state }
    private var publishedState: (state: AppState, context: UpdateContext)?
    private var stopped = false, pending = false, pendingManual = false
    private var workerTask: Task<Void, Never>?
    private var lastLoggedPhase: AuthPhase = .idle, lastLoggedDetail = "", lastLoggedAt: Int64 = 0

    public init(
        store: AppStore, logger: LogStore? = nil, snapshot: EngineSnapshot,
        retryDelays: [TimeInterval] = [1.0, 2.0], ipWaitTimeout: TimeInterval = 5.0,
        authenticate: @escaping AuthenticateClosure,
        onUpdate: UpdateClosure? = nil
    ) {
        self.init(store: store, logger: logger, snapshot: snapshot, retryDelays: retryDelays, ipWaitTimeout: ipWaitTimeout,
                  authenticateWithCredentials: { config, _, ip, stillConnected in await authenticate(config, ip, stillConnected) },
                  onUpdate: onUpdate)
    }

    public init(
        store: AppStore, logger: LogStore? = nil, snapshot: EngineSnapshot,
        retryDelays: [TimeInterval] = [1.0, 2.0], ipWaitTimeout: TimeInterval = 5.0,
        onUpdate: UpdateClosure? = nil
    ) {
        self.init(store: store, logger: logger, snapshot: snapshot, retryDelays: retryDelays, ipWaitTimeout: ipWaitTimeout,
                  authenticateWithCredentials: { _, credentials, ip, stillConnected in
                      await LoginService.login(credentials: credentials, ip: ip, stillConnected: stillConnected)
                  }, onUpdate: onUpdate)
    }

    private init(
        store: AppStore, logger: LogStore?, snapshot: EngineSnapshot, retryDelays: [TimeInterval], ipWaitTimeout: TimeInterval,
        authenticateWithCredentials: @escaping AuthenticateWithCredentials, onUpdate: UpdateClosure?
    ) {
        self.store = store
        self.logger = logger ?? LogStore(paths: store.paths)
        self.snapshot = snapshot
        self.retryDelays = retryDelays
        self.ipWaitTimeout = ipWaitTimeout
        authenticate = authenticateWithCredentials
        self.onUpdate = onUpdate
        let loaded = store.loadState()
        authentication = CampusAuthentication(state: loaded)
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
        if manual { authentication.requestManualCheck() }
        defer { finishCycle() }

        while !stopped && !Task.isCancelled {
            let current = snapshot.read()
            let generationChanged = authentication.observeNetworkGeneration(current.generation)
            guard current.permissionAuthorized, let network = selectNetwork(current.networks) else {
                record(authentication.loseCampusNetwork(permissionAuthorized: current.permissionAuthorized, now: timestamp))
                return
            }
            authentication.observeCampusNetwork(network)
            guard let address = network.usableAddress else {
                guard authentication.shouldWaitForAddress(networkChanged: generationChanged, manual: manual) else { return }
                record(authentication.waitForAddress(now: timestamp))
                await pollUntil(timeout: ipWaitTimeout, stepMs: 100) { snapshot.read().generation != current.generation }
                if snapshot.read().generation != current.generation { continue }
                return
            }

            let configSnapshot = store.authenticationConfig()
            let revision = configSnapshot.revision
            let config: (settings: AppConfig, credentials: CampusCredentials)
            switch configSnapshot.config {
            case .failure(let error):
                record(authentication.rejectConfiguration(error, revision: revision, now: timestamp))
                return
            case .success(let value):
                config = value
            }

            let attempt: CampusAuthentication.Attempt
            switch authentication.nextAttempt(network: network, revision: revision, fingerprint: configFingerprint(config.settings), now: .now) {
            case .reuseSession:
                return
            case .credentialsBlocked:
                record(authentication.reportBlockedCredentials(now: timestamp))
                return
            case .signIn(let value):
                attempt = value
            }

            let context = UpdateContext(networkGeneration: current.generation, credentialRevision: attempt.credentialRevision)
            let stillConnected: @Sendable () -> Bool = { [snapshot, store] in
                !Task.isCancelled && context.isCurrent(snapshot: snapshot, store: store)
            }
            guard stillConnected() else { continue }

            authentication.beginAttempt(attempt)
            publish()

            let (outcome, route) = await authenticate(config.settings, config.credentials, address.rawValue, stillConnected)
            guard !stopped, !Task.isCancelled else { return }
            if !stillConnected() {
                if pending { return }
                continue
            }
            record(authentication.completeAttempt(attempt, outcome: outcome, route: route, now: timestamp, instant: .now))
            guard case .retry = outcome, !state.authenticationAttemptsExhausted else { return }
            let delayIndex = Int(state.attempt) - 1
            if retryDelays.indices.contains(delayIndex) {
                await pollUntil(timeout: retryDelays[delayIndex], stepMs: 50) { !stillConnected() }
            }
        }
    }

    private var timestamp: Int64 { Int64(Date().timeIntervalSince1970) }

    private func pollUntil(timeout: TimeInterval, stepMs: Int, stopWhen: () -> Bool) async {
        guard timeout > 0 else { return }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeout * 1000)))
        while !stopped && !Task.isCancelled && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(stepMs))
            if stopWhen() { return }
        }
    }

    private func record(_ changed: Bool) {
        guard currentUpdateContext() != nil else { return }
        if changed && (state.phase != lastLoggedPhase || state.detail != lastLoggedDetail || state.checkedAt - lastLoggedAt >= 60) {
            lastLoggedPhase = state.phase
            lastLoggedDetail = state.detail
            lastLoggedAt = state.checkedAt
            logger.append(state: state)
        }
        publish()
    }

    private func finishCycle() {
        authentication.finishCheck()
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
        guard let generation = authentication.networkGeneration, !stopped else { return nil }
        let context = UpdateContext(networkGeneration: generation, credentialRevision: authentication.updateCredentialRevision)
        return context.isCurrent(snapshot: snapshot, store: store) ? context : nil
    }
}
