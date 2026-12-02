import Foundation
import OSLog

private let configKeyV2 = "config.v2", legacyConfigKeyV1 = "config.v1", stateKey = "state.v1"

private struct StoredPreferences: Codable {
    var username: String
    var launchAtLogin: Bool

    init(config: AppConfig) {
        username = config.username
        launchAtLogin = config.launchAtLogin
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? true
    }

    static func encode(_ config: AppConfig) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(Self(config: config))
    }
}

private struct LegacyStoredConfig: Decodable { let username, password: String? }

public final class AppStore: @unchecked Sendable {
    private let defaults: UserDefaults, secretStore: any SecretStore
    private let lock = NSLock(), saveLock = NSLock()
    public let paths: AppPaths
    private var storedConfig: AppConfig, configError: AppError?
    private var authenticationCredentials: Result<CampusCredentials, AppError>
    private var authenticationRevision: UInt64 = 0
    private var passwordFallbackURL: URL { paths.data.appendingPathComponent("password") }

    public init(defaults: UserDefaults = .standard, paths: AppPaths = AppPaths(), secretStore: any SecretStore = KeychainSecretStore()) {
        self.defaults = defaults; self.paths = paths; self.secretStore = secretStore
        let pwURL = paths.data.appendingPathComponent("password")
        var loaded = AppConfig.default, legacyPW: String?, hadLegacy = false
        var migratedLegacy = false

        let previousPreferences = defaults.data(forKey: configKeyV2)
        if let data = previousPreferences {
            if let p = try? JSONDecoder().decode(StoredPreferences.self, from: data) {
                loaded = AppConfig(username: p.username, password: "", launchAtLogin: p.launchAtLogin)
            } else { configError = AppError(message: "配置格式错误，无法读取已保存设置。") }
        } else if let (data, err) = defaults.data(forKey: legacyConfigKeyV1).map({ ($0, "配置格式错误，无法读取旧版设置。") })
                    ?? (try? Data(contentsOf: paths.legacyConfig)).map({ ($0, "旧配置格式错误，无法完成迁移。") }) {
            hadLegacy = true
            if let legacy = try? JSONDecoder().decode(LegacyStoredConfig.self, from: data) {
                loaded.username = legacy.username ?? ""
                if let pw = legacy.password, !pw.isEmpty { legacyPW = pw }
            } else { configError = AppError(message: err) }
        }
        if configError == nil, legacyPW == nil, let pw = (try? String(contentsOf: pwURL, encoding: .utf8)), !pw.isEmpty { legacyPW = pw }
        if configError == nil {
            do {
                if let kc = try secretStore.loadPassword(), !kc.isEmpty {
                    loaded.password = kc
                } else if let legacyPW {
                    loaded.password = legacyPW
                    try secretStore.savePassword(legacyPW)
                }
                if previousPreferences != nil || hadLegacy || legacyPW != nil {
                    let encoded = try StoredPreferences.encode(loaded)
                    if encoded != previousPreferences { defaults.set(encoded, forKey: configKeyV2) }
                }
                migratedLegacy = hadLegacy || legacyPW != nil
            } catch {
                if let legacyPW {
                    loaded.password = legacyPW
                } else if case .encodingFailure? = error as? SecretStoreError {
                    configError = AppError(message: "无法读取保存的校园网密码，请在设置中重新输入。")
                } else {
                    configError = AppError(message: "无法读取校园网密码，请解锁系统钥匙串并允许本应用访问。")
                }
            }
        }
        storedConfig = loaded
        if let configError {
            authenticationCredentials = .failure(configError)
        } else {
            authenticationCredentials = Result { () throws(AppError) in
                try CampusCredentials(config: loaded)
            }
        }
        if migratedLegacy { clearLegacy(pwURL) }
    }

    private func clearLegacy(_ pwURL: URL) {
        defaults.removeObject(forKey: legacyConfigKeyV1)
        try? FileManager.default.removeItem(at: paths.legacyConfig)
        try? FileManager.default.removeItem(at: pwURL)
    }

    public var settings: AppConfig { lock.withLock { storedConfig } }
    public func config() -> Result<AppConfig, AppError> { lock.withLock { configError.map { .failure($0) } ?? .success(storedConfig) } }
    public func effectiveConfig() -> Result<AppConfig, AppError> { authenticationConfig().config.map(\.settings) }

    func authenticationConfig() -> (config: Result<(settings: AppConfig, credentials: CampusCredentials), AppError>, revision: UInt64) {
        lock.withLock {
            (authenticationCredentials.map { (settings: storedConfig, credentials: $0) }, authenticationRevision)
        }
    }

    func isCurrentAuthenticationConfig(_ revision: UInt64) -> Bool {
        lock.withLock { authenticationRevision == revision }
    }

    public func saveConfig(_ config: AppConfig) throws {
        let credentials: CampusCredentials
        do {
            credentials = try CampusCredentials(config: config)
        } catch {
            throw StoreError.invalidConfig(error.message)
        }
        let encoded = try StoredPreferences.encode(config)
        try saveLock.withLock {
            try secretStore.savePassword(credentials.password)
            lock.withLock {
                if configError != nil || storedConfig.username != config.username || storedConfig.password != config.password {
                    authenticationRevision &+= 1
                }
                storedConfig = config
                configError = nil
                authenticationCredentials = .success(credentials)
                if defaults.data(forKey: configKeyV2) != encoded { defaults.set(encoded, forKey: configKeyV2) }
            }
            clearLegacy(passwordFallbackURL)
        }
    }

    public func loadState() -> AppState {
        lock.withLock {
            if let data = defaults.data(forKey: stateKey), var s = try? JSONDecoder().decode(AppState.self, from: data) { s.checking = false; return s }
            if let data = try? Data(contentsOf: paths.legacyState), var s = try? JSONDecoder().decode(AppState.self, from: data) {
                s.checking = false; if let enc = try? JSONEncoder().encode(s) { defaults.set(enc, forKey: stateKey) }; return s
            }
            return AppState()
        }
    }

    public func saveState(_ state: AppState) {
        lock.withLock { if let enc = try? JSONEncoder().encode(state) { defaults.set(enc, forKey: stateKey) } }
    }

    public enum StoreError: LocalizedError, Equatable {
        case invalidConfig(String)
        public var errorDescription: String? { switch self { case .invalidConfig(let r): r } }
    }
}

public final class LogStore: @unchecked Sendable {
    private let paths: AppPaths, lock = NSLock(), osLogger = Logger(subsystem: AppConstants.bundleIdentifier, category: "network")
    private let formatter: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f }()
    private var lastCleanupDay: String?

    public init(paths: AppPaths) { self.paths = paths }
    public func append(state: AppState) { append(rawMessage: "[\(state.phase.rawValue.isEmpty ? "idle" : state.phase.rawValue)] \(routeLabel(state.route)) / \(state.detail)") }
    public func append(rawMessage: String) {
        osLogger.info("\(rawMessage, privacy: .public)")
        lock.withLock {
            let now = Date(), ts = formatter.string(from: now), day = String(ts.prefix(10)), line = "\(ts) \(rawMessage)"
            do {
                if !FileManager.default.fileExists(atPath: paths.logs.path) { try ensurePrivateDirectory(paths.logs) }
                if lastCleanupDay != day { cleanup(now: now); lastCleanupDay = day }
                let file = paths.logs.appendingPathComponent("\(day).log")
                if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
                let handle = try FileHandle(forWritingTo: file); defer { try? handle.close() }
                try handle.seekToEnd(); try handle.write(contentsOf: Data((line + "\n").utf8))
            } catch { osLogger.error("日志写入失败：\(error.localizedDescription, privacy: .public)") }
        }
    }

    private func cleanup(now: Date) {
        for entry in (try? FileManager.default.contentsOfDirectory(at: paths.logs, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] where entry.pathExtension == "log" {
            if let date = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               now.timeIntervalSince(date) > 7 * 86400 { try? FileManager.default.removeItem(at: entry) }
        }
    }
}
