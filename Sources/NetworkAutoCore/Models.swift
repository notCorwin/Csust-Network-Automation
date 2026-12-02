import CryptoKit
import Darwin
import Foundation

public enum AppConstants {
    public static let displayName = "Csust-Network-Automation"
    public static let bundleIdentifier = "com.nowaywastaken.csustautologin"
    public static let defaultCampusSSID = "CSUST-Student"
    public static let defaultCampusLoginURL = URL(string: "https://login.csust.edu.cn:802/eportal/portal/login")!
    public static let defaultCampusPortalPageURL = URL(string: "https://login.csust.edu.cn")!
    public static let loginRequestTimeoutSecs: TimeInterval = 15
    public static let settingsWindowIdentifier = "com.nowaywastaken.networkauto.settings"
}

public struct AppError: Error, LocalizedError, Sendable, Equatable {
    public let message: String
    public init(message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum AuthPhase: String, Codable, Equatable, Sendable {
    case idle = "", permission, outside, waitingIP = "waiting_ip", loggingIn = "login"
    case online, retry, credentials, configError = "config_error"
    public init(from decoder: Decoder) throws {
        self = AuthPhase(rawValue: (try? decoder.singleValueContainer().decode(String.self)) ?? "") ?? .idle
    }
}

public struct AppConfig: Equatable, Sendable {
    public var username, password: String
    public var launchAtLogin: Bool
    public static let `default` = AppConfig(username: "", password: "")

    public init(username: String, password: String, launchAtLogin: Bool = true) {
        self.username = username
        self.password = password
        self.launchAtLogin = launchAtLogin
    }

    public func validationError() -> String? {
        do {
            _ = try CampusCredentials(config: self)
            return nil
        } catch {
            return error.message
        }
    }
}

struct CampusCredentials: Sendable {
    let username: String
    let password: String

    init(config: AppConfig) throws(AppError) {
        let username = config.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !username.isEmpty, !config.password.isEmpty else {
            throw AppError(message: "账号或密码为空，请在设置中补充。")
        }
        self.username = username
        password = config.password
    }
}

public struct AppPaths: Sendable {
    public let data, legacyConfig, legacyState, logs: URL
}

public extension AppPaths {
    init(fileManager: FileManager = .default) {
        let home = fileManager.homeDirectoryForCurrentUser
        let data = home.appendingPathComponent("Library/Application Support/csust-auto-login", isDirectory: true)
        self.init(
            data: data, legacyConfig: data.appendingPathComponent("config.json"),
            legacyState: data.appendingPathComponent("state.json"),
            logs: home.appendingPathComponent("Library/Logs/csust-auto-login", isDirectory: true)
        )
    }
}

public func ensurePrivateDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
}

public enum AppInstanceLockError: Error, LocalizedError, Equatable {
    case alreadyRunning, openFailed(String), lockFailed(String)
    public var errorDescription: String? {
        switch self {
        case .alreadyRunning: "\(AppConstants.displayName) 已经在运行。"
        case .openFailed(let m): "无法打开运行锁：\(m)"
        case .lockFailed(let m): "无法取得运行锁：\(m)"
        }
    }
}

public final class AppInstanceLock: @unchecked Sendable {
    public let descriptor: Int32

    public init(path: URL) throws {
        for _ in 0..<3 {
            let fd = Darwin.open(path.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
            guard fd >= 0 else { throw AppInstanceLockError.openFailed(String(cString: strerror(errno))) }
            var info = stat(), pathInfo = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else {
                close(fd); throw AppInstanceLockError.lockFailed("运行锁文件类型或权限无效")
            }
            if flock(fd, LOCK_EX | LOCK_NB) != 0 {
                let err = errno; close(fd)
                throw (err == EWOULDBLOCK || err == EAGAIN) ? AppInstanceLockError.alreadyRunning : AppInstanceLockError.lockFailed(String(cString: strerror(err)))
            }
            if lstat(path.path, &pathInfo) == 0, pathInfo.st_dev == info.st_dev, pathInfo.st_ino == info.st_ino { descriptor = fd; return }
            close(fd)
        }
        throw AppInstanceLockError.lockFailed("运行锁状态不稳定")
    }

    deinit { _ = flock(descriptor, LOCK_UN); close(descriptor) }
}

public final class EngineSnapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var networks: [WiFiNetwork] = [], permissionAuthorized = false, generation: UInt64 = 0
    public init() {}

    public func update(networks: [WiFiNetwork], permissionAuthorized: Bool, pathChanged: Bool = false) {
        lock.withLock {
            if pathChanged || self.networks != networks || self.permissionAuthorized != permissionAuthorized {
                generation &+= 1
            }
            self.networks = networks
            self.permissionAuthorized = permissionAuthorized
        }
    }
    public func invalidateNetwork() { lock.withLock { generation &+= 1 } }
    public func read() -> (networks: [WiFiNetwork], permissionAuthorized: Bool, generation: UInt64) {
        lock.withLock { (networks, permissionAuthorized, generation) }
    }
}

public struct AppState: Codable, Equatable, Sendable {
    public var phase: AuthPhase = .idle, detail = "", network = "", route = "", configKey = ""
    public var checkedAt: Int64 = 0, lastSuccess: Int64?
    public var checking = false, credentialsBlocked = false
    public var attempt: UInt32 = 0

    private enum CodingKeys: String, CodingKey {
        case phase, detail, network, route, checking, attempt
        case checkedAt = "checked_at", lastSuccess = "last_success"
        case credentialsBlocked = "credentials_blocked", configKey = "config_key"
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        phase = try c.decodeIfPresent(AuthPhase.self, forKey: .phase) ?? .idle
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        network = try c.decodeIfPresent(String.self, forKey: .network) ?? ""
        route = try c.decodeIfPresent(String.self, forKey: .route) ?? ""
        checkedAt = try c.decodeIfPresent(Int64.self, forKey: .checkedAt) ?? 0
        checking = try c.decodeIfPresent(Bool.self, forKey: .checking) ?? false
        lastSuccess = try c.decodeIfPresent(Int64.self, forKey: .lastSuccess)
        credentialsBlocked = try c.decodeIfPresent(Bool.self, forKey: .credentialsBlocked) ?? false
        configKey = (try? c.decode(String.self, forKey: .configKey)) ?? (try? c.decode(UInt64.self, forKey: .configKey)).map(String.init) ?? ""
        attempt = try c.decodeIfPresent(UInt32.self, forKey: .attempt) ?? 0
    }

    @discardableResult
    public mutating func transition(phase: AuthPhase, detail: String, now: Int64) -> Bool {
        let changed = self.phase != phase || self.detail != detail
        self.phase = phase
        self.detail = detail
        if changed || checking || phase == .online { checkedAt = now }
        if phase == .online { lastSuccess = now }
        return changed
    }
}

enum AuthRoute: String, CaseIterable, Sendable {
    case direct, system

    var label: String {
        switch self {
        case .direct: "直连"
        case .system: "系统代理"
        }
    }
}

public func routeLabel(_ route: String) -> String { AuthRoute(rawValue: route)?.label ?? "尚未选择" }
public func routeNames() -> [String] { AuthRoute.allCases.map(\.rawValue) }
private func sha256Hex(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
public func configFingerprint(_ config: AppConfig) -> String {
    sha256Hex([config.username, sha256Hex(config.password), AppConstants.defaultCampusSSID, AppConstants.defaultCampusLoginURL.absoluteString].joined(separator: "\u{0}"))
}
