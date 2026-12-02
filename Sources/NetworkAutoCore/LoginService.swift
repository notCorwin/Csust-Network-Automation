import Foundation

public enum AuthOutcome: Equatable, Sendable { case online, credentials, retry(String), networkChanged }

private final class LoginSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var location: String?
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest: URLRequest) async -> URLRequest? {
        lock.withLock { location = response.value(forHTTPHeaderField: "Location") }; return nil
    }
    func redirectLocation() -> String? { lock.withLock { location } }
}

public enum LoginService {
    private static let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    public static func percentEncodeQueryComponent(_ value: String) -> String { value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value }

    public static func makeRequest(url: URL, parameters: [(String, String)], referer: String) -> URLRequest? {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        c.percentEncodedQuery = parameters.map { "\(percentEncodeQueryComponent($0.0))=\(percentEncodeQueryComponent($0.1))" }.joined(separator: "&")
        guard let reqURL = c.url else { return nil }
        var req = URLRequest(url: reqURL)
        req.httpMethod = "GET"; req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue(referer, forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
        return req
    }

    public static func login(
        config: AppConfig, ip: String, stillConnected: @escaping @Sendable () -> Bool,
        serverURL: URL? = nil, systemProxy: URL? = nil, timeout: TimeInterval = AppConstants.loginRequestTimeoutSecs
    ) async -> (AuthOutcome, String) {
        let credentials: CampusCredentials
        do {
            credentials = try CampusCredentials(config: config)
        } catch {
            return (.retry(error.message), "")
        }
        return await login(credentials: credentials, ip: ip, stillConnected: stillConnected,
                           serverURL: serverURL, systemProxy: systemProxy, timeout: timeout)
    }

    static func login(
        credentials: CampusCredentials, ip: String, stillConnected: @escaping @Sendable () -> Bool,
        serverURL: URL? = nil, systemProxy: URL? = nil, timeout: TimeInterval = AppConstants.loginRequestTimeoutSecs
    ) async -> (AuthOutcome, String) {
        let target = serverURL ?? AppConstants.defaultCampusLoginURL
        let params = [
            ("callback", "dr1003"), ("login_method", "1"), ("user_account", ",0,\(credentials.username)"),
            ("user_password", credentials.password), ("wlan_user_ip", ip), ("wlan_user_ipv6", ""), ("wlan_user_mac", "000000000000"),
            ("wlan_ac_ip", ""), ("wlan_ac_name", ""), ("jsVersion", "4.2.1"), ("terminal_type", "1"), ("lang", "zh-cn"), ("v", "8207")
        ]
        var origin = URLComponents(url: target, resolvingAgainstBaseURL: false); origin?.path = "/"; origin?.query = nil; origin?.fragment = nil
        let referer = origin?.url?.absoluteString ?? ""
        var errors: [String] = [], lastRoute = ""

        for route in AuthRoute.allCases {
            if !stillConnected() || Task.isCancelled { return (.networkChanged, lastRoute) }
            lastRoute = route.rawValue
            guard let request = makeRequest(url: target, parameters: params, referer: referer) else { errors.append("认证地址无效"); continue }
            let response = await perform(request: request, route: route, shouldContinue: stillConnected, systemProxy: systemProxy, timeout: timeout)
            if !stillConnected() || Task.isCancelled { return (.networkChanged, lastRoute) }
            switch response {
            case .failure(let err):
                errors.append("\(route.label)：\(err.message)")
            case .success(let res):
                let outcome: AuthOutcome
                if (300...399).contains(res.status) { outcome = parseResponse(res.redirect ?? "") }
                else if (200...299).contains(res.status) {
                    guard let text = String(data: res.body, encoding: .utf8) else { errors.append("\(route.label)：响应读取失败"); continue }
                    outcome = parseResponse(text)
                } else { errors.append("\(route.label)：认证服务器返回 HTTP \(res.status)"); continue }
                if case .retry(let detail) = outcome { errors.append("\(route.label)：\(detail)") } else { return (outcome, lastRoute) }
            }
        }
        return (.retry(errors.joined(separator: "；")), lastRoute)
    }

    private static func perform(
        request: URLRequest, route: AuthRoute, shouldContinue: @escaping @Sendable () -> Bool, systemProxy: URL?, timeout: TimeInterval
    ) async -> Result<(status: Int, body: Data, redirect: String?), AppError> {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false; cfg.timeoutIntervalForRequest = timeout; cfg.timeoutIntervalForResource = timeout
        cfg.httpShouldSetCookies = false; cfg.urlCache = nil; cfg.httpCookieStorage = nil
        switch route {
        case .direct:
            cfg.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0]
        case .system:
            if let systemProxy, let proxy = URLComponents(url: systemProxy, resolvingAgainstBaseURL: false),
               let host = proxy.host, let scheme = proxy.scheme?.lowercased() {
                let port = proxy.port ?? (scheme == "https" ? 443 : 80)
                cfg.connectionProxyDictionary = ["HTTPEnable": 1, "HTTPProxy": host, "HTTPPort": port, "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": port]
            }
        }

        let delegate = LoginSessionDelegate(), session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let watchdog = Task {
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int((timeout + 1) * 1000)))
            while !Task.isCancelled {
                if !shouldContinue() || ContinuousClock.now >= deadline { session.invalidateAndCancel(); return }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        defer { watchdog.cancel() }

        do {
            let (data, resp) = try await session.data(for: request)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let redirect = delegate.redirectLocation() { return .success((code == 0 ? 302 : code, data, redirect)) }
            return code == 0 ? .failure(AppError(message: "连接中断")) : .success((code, data, nil))
        } catch {
            if !shouldContinue() || Task.isCancelled { return .failure(AppError(message: "检查已停止")) }
            let msg = switch (error as? URLError)?.code {
            case .timedOut: "连接超时"
            case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet: "无法建立连接（请检查网络或代理是否启动）"
            default: "连接中断"
            }
            return .failure(AppError(message: msg))
        }
    }
}

public func parseResponse(_ text: String) -> AuthOutcome {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    var jsonText = trimmed
    if let open = trimmed.firstIndex(of: "("), trimmed[..<open].trimmingCharacters(in: .whitespacesAndNewlines) == "dr1003",
       let close = trimmed.lastIndex(of: ")"), close > open {
        jsonText = String(trimmed[trimmed.index(after: open)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
        if jsonText.hasSuffix(";") { jsonText.removeLast() }
    }
    let obj = (try? JSONSerialization.jsonObject(with: Data(jsonText.utf8))) as? [String: Any]
    let msg = ((obj?["msg"] as? String) ?? trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = msg.lowercased()
    let credWords = ["密码错误", "账号错误", "帐号错误", "账号不存在", "用户不存在", "用户名或密码错误", "账号已欠费", "password error", "incorrect password", "wrong password", "invalid password", "invalid credentials", "username or password", "account does not exist", "user not found"]
    if credWords.contains(where: lower.contains) { return .credentials }
    let norm = msg.trimmingCharacters(in: CharacterSet(charactersIn: "!.！")).lowercased()
    let online = msg.contains("已经在线") || msg.contains("已在线") || ["already online", "user already online", "user is already online"].contains(norm)
    if (obj?["result"] as? NSNumber)?.intValue == 1 || (obj?["result"] as? String) == "1" || online || trimmed.contains("Dr.COMWebLoginID_3.htm") { return .online }
    if trimmed.contains("认证超时") { return .retry("认证超时，将自动重试。") }
    if trimmed.contains("Dr.COMWebLoginID_2.htm") { return .retry("认证被拒绝，请检查认证参数。") }
    return .retry("未收到可确认的认证结果，将自动重试。")
}
