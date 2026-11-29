import Foundation
import OSLog

private let configKeyV2 = "config.v2", legacyConfigKeyV1 = "config.v1", stateKey = "state.v1"

private struct StoredPreferences: Codable {
    var username, campusSSID, loginURLString, clashControllerAddress: String
    var launchAtLogin: Bool

    init(from c: AppConfig) {
        username = c.username; campusSSID = c.trimmedSSID
        loginURLString = c.loginURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        launchAtLogin = c.launchAtLogin; clashControllerAddress = c.clashControllerAddress.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        campusSSID = try c.decodeIfPresent(String.self, forKey: .campusSSID) ?? AppConstants.defaultCampusSSID
        loginURLString = try c.decodeIfPresent(String.self, forKey: .loginURLString) ?? AppConstants.defaultCampusLoginURL.absoluteString
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? true
        clashControllerAddress = try c.decodeIfPresent(String.self, forKey: .clashControllerAddress) ?? ""
    }
}

private struct LegacyStoredConfig: Decodable { let username, password: String? }

public final class AppStore: @unchecked Sendable {
    private let defaults: UserDefaults, secretStore: any SecretStore, lock = NSLock()
    public let paths: AppPaths
    private var storedConfig = AppConfig.default, configError: String?
    private var passwordFallbackURL: URL { paths.data.appendingPathComponent("password") }

    public init(defaults: UserDefaults = .standard, paths: AppPaths = AppPaths(), secretStore: any SecretStore = KeychainSecretStore()) {
        self.defaults = defaults; self.paths = paths; self.secretStore = secretStore
        let pwURL = paths.data.appendingPathComponent("password")
        var loaded = AppConfig.default, legacyPW: String?, hadLegacy = false

        if let data = defaults.data(forKey: configKeyV2) {
            if let p = try? JSONDecoder().decode(StoredPreferences.self, from: data) {
                loaded = AppConfig(username: p.username, password: "", campusSSID: p.campusSSID, loginURLString: p.loginURLString, launchAtLogin: p.launchAtLogin, clashControllerAddress: p.clashControllerAddress)
            } else { configError = "配置格式错误，无法读取已保存设置。" }
        } else if let (data, err) = defaults.data(forKey: legacyConfigKeyV1).map({ ($0, "配置格式错误，无法读取旧版设置。") })
                    ?? (try? Data(contentsOf: paths.legacyConfig)).map({ ($0, "旧配置格式错误，无法完成迁移。") }) {
            hadLegacy = true
            if let legacy = try? JSONDecoder().decode(LegacyStoredConfig.self, from: data) {
                loaded.username = legacy.username ?? ""
                if let pw = legacy.password, !pw.isEmpty { legacyPW = pw }
            } else { configError = err }
        }
        if configError == nil, legacyPW == nil, let pw = (try? String(contentsOf: pwURL, encoding: .utf8)), !pw.isEmpty { legacyPW = pw }
        if configError == nil {
            do {
                if let kc = try secretStore.loadPassword(), !kc.isEmpty {
                    loaded.password = kc
                    if hadLegacy { clearLegacy(pwURL) } else { try? FileManager.default.removeItem(at: pwURL) }
                } else if let legacyPW {
                    loaded.password = legacyPW; try secretStore.savePassword(legacyPW); persistV2(loaded); clearLegacy(pwURL)
                } else if hadLegacy {
                    persistV2(loaded); clearLegacy(pwURL)
                }
            } catch {
                if let legacyPW { loaded.password = legacyPW } else { configError = error.localizedDescription }
            }
        }
        storedConfig = loaded
    }

    private func persistV2(_ c: AppConfig) {
        if let data = try? JSONEncoder().encode(StoredPreferences(from: c)) { defaults.set(data, forKey: configKeyV2) }
    }
    private func clearLegacy(_ pwURL: URL) {
        defaults.removeObject(forKey: legacyConfigKeyV1)
        try? FileManager.default.removeItem(at: paths.legacyConfig)
        try? FileManager.default.removeItem(at: pwURL)
    }

    public func config() -> Result<AppConfig, AppError> { lock.withLock { configError.map { .failure(AppError(message: $0)) } ?? .success(storedConfig) } }
    public func effectiveConfig() -> Result<AppConfig, AppError> { config().flatMap { c in c.validationError().map { .failure(AppError(message: $0)) } ?? .success(c) } }

    public func saveConfig(_ config: AppConfig) throws {
        if let err = config.validationError() { throw StoreError.invalidConfig(err) }
        let encoded = try JSONEncoder().encode(StoredPreferences(from: config))
        try secretStore.savePassword(config.password)
        lock.withLock { storedConfig = config; configError = nil; defaults.set(encoded, forKey: configKeyV2); clearLegacy(passwordFallbackURL) }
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
    private var lastCleanupDay: String?, recentLines: [String] = []

    public init(paths: AppPaths) { self.paths = paths }
    public func append(state: AppState) { append(rawMessage: "[\(state.phase.rawValue.isEmpty ? "idle" : state.phase.rawValue)] \(routeLabel(state.route)) / \(state.detail)") }
    public func recentEntries(limit: Int = 15) -> [String] { lock.withLock { Array(recentLines.suffix(max(0, limit))) } }

    public func append(rawMessage: String) {
        osLogger.info("\(rawMessage, privacy: .public)")
        lock.withLock {
            let now = Date(), ts = formatter.string(from: now), day = String(ts.prefix(10)), line = "\(ts) \(rawMessage)"
            recentLines.append(line)
            if recentLines.count > 30 { recentLines.removeFirst(recentLines.count - 30) }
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
