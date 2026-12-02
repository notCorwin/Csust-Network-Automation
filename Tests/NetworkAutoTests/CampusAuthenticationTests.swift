import Testing

@testable import NetworkAutoCore

@Suite("Campus authentication")
struct CampusAuthenticationTests {
    private let campus = WiFiNetwork(
        interfaceName: "en0", ssid: AppConstants.defaultCampusSSID, bssid: "aa", ip: "10.183.0.2"
    )

    @Test("Cached sessions expire after one minute and end when the network changes")
    func sessionReuse() throws {
        let now = ContinuousClock.now
        var auth = CampusAuthentication(state: AppState())
        _ = auth.observeNetworkGeneration(1)
        auth.observeCampusNetwork(campus)
        let login = try #require(
            attempt(from: auth.nextAttempt(network: campus, revision: 1, fingerprint: "a", now: now)))
        auth.beginAttempt(login)
        #expect(auth.state.phase == .loggingIn)
        _ = auth.completeAttempt(login, outcome: .online, route: "direct", now: 100, instant: now)
        #expect(auth.state.lastSuccess == 100 && auth.state.attempt == 0 && !auth.state.checking)
        #expect(
            auth.nextAttempt(network: campus, revision: 1, fingerprint: "a", now: now + .seconds(59)) == .reuseSession)

        let expires = now + .seconds(60)
        let confirmation = try #require(
            attempt(from: auth.nextAttempt(network: campus, revision: 1, fingerprint: "a", now: expires)))
        auth.beginAttempt(confirmation)
        #expect(auth.state.phase == .online && auth.state.checking)
        _ = auth.completeAttempt(confirmation, outcome: .online, route: "direct", now: 160, instant: expires)
        #expect(auth.state.lastSuccess == 160)

        _ = auth.observeNetworkGeneration(2)
        let freshLogin = try #require(
            attempt(from: auth.nextAttempt(network: campus, revision: 1, fingerprint: "a", now: expires)))
        auth.beginAttempt(freshLogin)
        #expect(auth.state.phase == .loggingIn && auth.state.route.isEmpty)
    }

    @Test("Credential rejection survives reload and is lifted by a credential change or manual check")
    func credentialBlock() throws {
        let now = ContinuousClock.now
        let config = AppConfig(username: "account", password: "original")
        let changedConfig = AppConfig(username: "account", password: "changed")
        var auth = CampusAuthentication(state: AppState())
        _ = auth.observeNetworkGeneration(1)
        auth.observeCampusNetwork(campus)
        let login = try #require(
            attempt(
                from: auth.nextAttempt(network: campus, revision: 0, fingerprint: configFingerprint(config), now: now)))
        auth.beginAttempt(login)
        _ = auth.completeAttempt(login, outcome: .credentials, route: "direct", now: 100, instant: now)
        #expect(auth.state.warrantsHotspotFallback(on: campus))

        var reloaded = CampusAuthentication(state: auth.state)
        _ = reloaded.observeNetworkGeneration(1)
        #expect(
            reloaded.nextAttempt(network: campus, revision: 0, fingerprint: configFingerprint(config), now: now)
                == .credentialsBlocked)
        #expect(
            attempt(
                from: reloaded.nextAttempt(
                    network: campus, revision: 1, fingerprint: configFingerprint(changedConfig), now: now)) != nil)
        #expect(!reloaded.state.credentialsBlocked)

        var reloadedWithChangedPassword = CampusAuthentication(state: auth.state)
        _ = reloadedWithChangedPassword.observeNetworkGeneration(1)
        #expect(
            attempt(
                from: reloadedWithChangedPassword.nextAttempt(
                    network: campus, revision: 0, fingerprint: configFingerprint(changedConfig), now: now
                )) != nil)

        auth.requestManualCheck()
        #expect(
            attempt(
                from: auth.nextAttempt(network: campus, revision: 0, fingerprint: configFingerprint(config), now: now))
                != nil)
        #expect(!auth.state.credentialsBlocked && auth.state.attempt == 0)
    }

    @Test("Hotspot fallback begins after the third retry for the same campus network")
    func retryExhaustion() throws {
        let now = ContinuousClock.now
        var auth = CampusAuthentication(state: AppState())
        _ = auth.observeNetworkGeneration(1)
        auth.observeCampusNetwork(campus)
        for retry in 1...3 {
            let login = try #require(
                attempt(from: auth.nextAttempt(network: campus, revision: 0, fingerprint: "a", now: now)))
            auth.beginAttempt(login)
            _ = auth.completeAttempt(login, outcome: .retry("temporary"), route: "system", now: 100, instant: now)
            #expect(auth.state.attempt == UInt32(retry))
            #expect(auth.state.checking == (retry < 3))
            #expect(auth.state.warrantsHotspotFallback(on: campus) == (retry == 3))
        }
        let otherCampus = WiFiNetwork(
            interfaceName: "en0", ssid: AppConstants.defaultCampusSSID, bssid: "bb", ip: "10.183.0.3"
        )
        #expect(!auth.state.warrantsHotspotFallback(on: otherCampus))
    }

    private func attempt(from next: CampusAuthentication.NextAttempt) -> CampusAuthentication.Attempt? {
        guard case .signIn(let attempt) = next else { return nil }
        return attempt
    }
}
