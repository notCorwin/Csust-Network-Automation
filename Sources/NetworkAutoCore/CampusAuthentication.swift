import Foundation

struct CampusAuthentication {
    enum NextAttempt: Equatable {
        case reuseSession
        case credentialsBlocked
        case signIn(Attempt)
    }

    struct Attempt: Equatable {
        fileprivate let network: WiFiNetwork
        let credentialRevision: UInt64
        fileprivate let confirming: Bool
    }

    private struct Session {
        let network: WiFiNetwork
        let credentialRevision: UInt64
        let expiresAt: ContinuousClock.Instant

        func matches(_ network: WiFiNetwork, revision: UInt64) -> Bool {
            self.network == network && credentialRevision == revision
        }
    }

    private static let credentialsMessage = "认证信息被拒绝，请在设置中修改账号密码，或打开校园网登录页查看。"

    private(set) var state: AppState
    private(set) var networkGeneration: UInt64?
    private var credentialRevision: UInt64?
    private var session: Session?

    init(state: AppState) {
        self.state = state
    }

    var updateCredentialRevision: UInt64? {
        switch state.phase {
        case .loggingIn, .online, .retry, .credentials, .configError: credentialRevision
        default: nil
        }
    }

    mutating func requestManualCheck() {
        session = nil
        state.credentialsBlocked = false
        state.attempt = 0
    }

    mutating func observeNetworkGeneration(_ generation: UInt64) -> Bool {
        guard networkGeneration != generation else { return false }
        networkGeneration = generation
        session = nil
        state.route = ""
        state.attempt = 0
        state.checking = false
        return true
    }

    mutating func loseCampusNetwork(permissionAuthorized: Bool, now: Int64) -> Bool {
        state.network = ""
        state.route = ""
        state.attempt = 0
        if !permissionAuthorized {
            return state.transition(phase: .permission, detail: "需要定位权限才能读取 Wi‑Fi 名称，请在系统设置中允许本 App。", now: now)
        }
        return state.transition(phase: .outside, detail: "未连接校园网（\(AppConstants.defaultCampusSSID)），等待网络变化。", now: now)
    }

    mutating func observeCampusNetwork(_ network: WiFiNetwork) {
        state.network = network.key
    }

    func shouldWaitForAddress(networkChanged: Bool, manual: Bool) -> Bool {
        networkChanged || manual || state.phase != .waitingIP || state.checking
    }

    mutating func waitForAddress(now: Int64) -> Bool {
        state.checking = true
        return state.transition(phase: .waitingIP, detail: "已连接校园 Wi‑Fi，等待分配 IPv4 地址…", now: now)
    }

    mutating func rejectConfiguration(_ error: AppError, revision: UInt64, now: Int64) -> Bool {
        credentialRevision = revision
        state.route = ""
        return state.transition(phase: .configError, detail: error.message, now: now)
    }

    mutating func nextAttempt(
        network: WiFiNetwork, revision: UInt64, fingerprint: @autoclosure () -> String, now: ContinuousClock.Instant
    ) -> NextAttempt {
        let matchingSession = session.flatMap { $0.matches(network, revision: revision) ? $0 : nil }
        if let matchingSession, now < matchingSession.expiresAt { return .reuseSession }

        if credentialRevision != revision {
            let key = fingerprint()
            if credentialRevision != nil || state.configKey != key {
                state.configKey = key
                state.credentialsBlocked = false
                state.attempt = 0
                state.route = ""
            }
            credentialRevision = revision
        }
        if state.credentialsBlocked { return .credentialsBlocked }
        return .signIn(
            Attempt(
                network: network, credentialRevision: revision,
                confirming: matchingSession != nil && state.phase == .online))
    }

    mutating func reportBlockedCredentials(now: Int64) -> Bool {
        state.transition(phase: .credentials, detail: Self.credentialsMessage, now: now)
    }

    mutating func beginAttempt(_ attempt: Attempt) {
        if state.attempt < .max { state.attempt += 1 }
        state.checking = true
        if !attempt.confirming { state.phase = .loggingIn }
        state.detail = attempt.confirming ? "正在确认校园网会话…" : "正在登录校园网…"
    }

    mutating func completeAttempt(
        _ attempt: Attempt, outcome: AuthOutcome, route: String, now: Int64, instant: ContinuousClock.Instant
    ) -> Bool {
        state.route = route
        switch outcome {
        case .online:
            session = Session(
                network: attempt.network, credentialRevision: attempt.credentialRevision,
                expiresAt: instant.advanced(by: .seconds(60)))
            state.attempt = 0
            state.checking = false
            return state.transition(phase: .online, detail: attempt.confirming ? "校园网会话有效。" : "登录成功或已经在线。", now: now)
        case .credentials:
            session = nil
            state.credentialsBlocked = true
            state.checking = false
            return reportBlockedCredentials(now: now)
        case .retry(let detail):
            session = nil
            state.checking = !state.authenticationAttemptsExhausted
            return state.transition(phase: .retry, detail: detail, now: now)
        case .networkChanged:
            session = nil
            state.checking = false
            return state.transition(phase: .retry, detail: "网络已变化，将重新检查。", now: now)
        }
    }

    mutating func finishCheck() {
        state.checking = false
    }
}

extension AppState {
    var authenticationAttemptsExhausted: Bool { attempt >= 3 }

    func warrantsHotspotFallback(on campus: WiFiNetwork) -> Bool {
        !checking && network == campus.key
            && (phase == .credentials || phase == .configError || (phase == .retry && authenticationAttemptsExhausted))
    }
}
