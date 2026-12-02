import AppKit
import CoreLocation
import Foundation
import HotspotCore
import Network
import NetworkAutoCore
import ServiceManagement

enum InternetStatus: Equatable {
    case waitingForPath, pathAvailable, pathUnavailable, sleeping

    var title: String {
        switch self {
        case .waitingForPath: "等待网络状态"
        case .pathAvailable: "未验证"
        case .pathUnavailable: "网络路径不可用"
        case .sleeping: "系统休眠中"
        }
    }

    var detail: String {
        switch self {
        case .waitingForPath: "正在读取 macOS 网络路径。"
        case .pathAvailable: "macOS 报告网络路径可用。"
        case .pathUnavailable: "macOS 当前没有建立可用路径，请检查系统网络设置。"
        case .sleeping: "系统唤醒后重新读取网络路径。"
        }
    }
}

enum StatusBarStatus: Equatable {
    case internet(InternetStatus)
    case switchingToHotspot
}

@MainActor
final class AppModel: NSObject, @preconcurrency CLLocationManagerDelegate {
    static let shared = AppModel()

    private(set) var config: AppConfig, state: AppState, permissionStatus: CLAuthorizationStatus
    private(set) var networks: [WiFiNetwork] = []
    private var internetStatus: InternetStatus = .waitingForPath {
        didSet { updateStatusBarStatus() }
    }
    private(set) var statusBarStatus: StatusBarStatus = .internet(.waitingForPath) {
        didSet {
            if statusBarStatus != oldValue { onStatusBarStatusChange?(statusBarStatus) }
        }
    }
    var onStatusBarStatusChange: ((StatusBarStatus) -> Void)?

    private let store = AppStore(), locationManager = CLLocationManager()
    private let wifiMonitor = WiFiMonitor(), wifiRecovery = WiFiRecovery(), wifiControlLock = WiFiControlLock()
    private let hotspot = HotspotController(discovery: RemoteHotspotDiscovery(), joiner: WiFiJoiner())
    private let hotspotIdentityCache = HotspotIdentityCache(), engineSnapshot = EngineSnapshot()
    private let pathQueue = DispatchQueue(label: "com.nowaywastaken.networkauto.path")
    private var pathMonitor: NWPathMonitor?, pathMonitorGeneration: UInt64 = 0

    private var ownsWiFiControl = false, wifiControlIssue: WiFiControlIssue?, networkSleeping = false
    private var ownedHotspotSSID: String?, ownedHotspotBSSID: String?, lastRequestedHotspotSSID: String?
    private var hotspotSearchStartedAt: ContinuousClock.Instant?, hotspotConfirmPollTask: Task<Void, Never>?
    private var profileRecognizesHotspot: Bool?, profileLookupGeneration: UInt = 0, profileLookupTime: ContinuousClock.Instant?
    private var campusAssociationFailures = 0, consecutiveCampusFallbacks = 0
    private var fallbackUntil: ContinuousClock.Instant?, wakeGraceUntil: ContinuousClock.Instant?, wakeGraceTask: Task<Void, Never>?
    private var lastPathSignature: PathSignature?, campusSearchTask: Task<Void, Never>?, connectivityTimer: Timer?
    private var wifiRecoveryDetail = ""
    private var authStateContext: AutoLoginEngine.UpdateContext?
    private var configSaveTask: Task<Void, Error>?

    private static let timeFormatter: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN"); f.dateFormat = "HH:mm:ss"; return f }()
    private lazy var engine = AutoLoginEngine(store: store, snapshot: engineSnapshot, onUpdate: { [weak self] state, context in
        DispatchQueue.main.async { [weak self] in
            guard let self, self.started, !self.networkSleeping,
                  context.isCurrent(snapshot: self.engineSnapshot, store: self.store) else { return }
            self.apply(state: state, context: context)
        }
    })

    private var started: Bool { connectivityTimer != nil }
    private var isLocationAuthorized: Bool { permissionStatus == .authorized }
    private var isWiredEthernet: Bool { lastPathSignature?.satisfied == true && lastPathSignature?.usesEthernet == true }
    private var activeHotspotSSID: String? { verifiedHotspotSSID(ownedHotspotSSID, bssid: ownedHotspotBSSID, networks: networks) }
    private var hasCurrentAuthState: Bool { authStateContext?.isCurrent(snapshot: engineSnapshot, store: store) == true }

    override private init() {
        self.config = store.settings
        self.state = store.loadState()
        self.permissionStatus = locationManager.authorizationStatus
        super.init()
        locationManager.delegate = self
    }

    func start() {
        guard !started else { return }
        state.phase = .idle; state.detail = ""
        if let launchIssue = syncLaunchAtLogin(enabled: config.launchAtLogin) { NSLog("%@", launchIssue) }

        hotspot.changed = { [weak self] in
            guard let self else { return }
            if let req = self.hotspot.requestedSSID { self.lastRequestedHotspotSSID = req }
            if self.hotspot.enabled { self.hotspotSearchStartedAt = self.hotspotSearchStartedAt ?? .now; self.wifiRecoveryDetail = self.hotspot.status }
            else { self.hotspotSearchStartedAt = nil }
            self.updateHotspotConfirmPolling()
            self.updateStatusBarStatus()
        }
        wifiRecovery.onResult = { [weak self] result in
            guard let self, self.started, !self.networkSleeping else { return }
            self.refreshNetworks()
            switch result {
            case .connected:
                self.campusAssociationFailures = 0; self.clearOwnedHotspot()
                self.wifiRecoveryDetail = "已连接校园 Wi‑Fi，正在检查校园网登录。"; Task { await self.engine.request() }
            case .absent:
                self.campusAssociationFailures = 0
                self.wifiRecoveryDetail = "未发现校园网（\(AppConstants.defaultCampusSSID)），正在查找个人热点。"; self.startHotspotIfAllowed()
            case .associationFailed:
                self.campusAssociationFailures += 1
                self.wifiRecoveryDetail = "连接校园 Wi‑Fi 失败（第 \(self.campusAssociationFailures) 次）；请检查系统 Wi‑Fi 设置。"
                if self.campusAssociationFailures >= 3 { self.campusAssociationFailures = 0; self.enterCampusFallback() }
            case .failed(let msg): self.wifiRecoveryDetail = msg
            case .cancelled: break
            }
        }
        wifiMonitor.onChange = { [weak self] in Task { @MainActor [weak self] in self?.requestCheck() } }
        wifiMonitor.start()

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(networkWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
        nc.addObserver(self, selector: #selector(networkDidWake), name: NSWorkspace.didWakeNotification, object: nil)

        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in Task { @MainActor [weak self] in self?.requestCheck() } }
        timer.tolerance = 3; RunLoop.main.add(timer, forMode: .common); connectivityTimer = timer
        startPathMonitoring()

        permissionStatus = locationManager.authorizationStatus
        if permissionStatus == .notDetermined {
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, self.started else { return }
                self.locationManager.requestWhenInUseAuthorization()
            }
        }

        if case .failure = store.effectiveConfig() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, self.started, !self.networkSleeping, case .failure = self.store.effectiveConfig() else { return }
                (NSApp.delegate as? AppDelegate)?.openSettingsWindow()
            }
        }
    }

    func stop() async {
        guard started else { return }
        connectivityTimer?.invalidate(); connectivityTimer = nil
        wakeGraceTask?.cancel(); wakeGraceTask = nil; hotspotConfirmPollTask?.cancel(); hotspotConfirmPollTask = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        stopPathMonitoring(); wifiRecovery.cancel(); campusSearchTask?.cancel()
        hotspot.setEnabled(false); wifiMonitor.stop()
        engineSnapshot.update(networks: [], permissionAuthorized: isLocationAuthorized, pathChanged: true)
        await engine.stop()
        if ownsWiFiControl {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                var done = false
                func finish() { guard !done else { return }; done = true; cont.resume() }
                let timeout = Task { @MainActor in guard (try? await Task.sleep(for: .seconds(5))) != nil else { return }; NSLog("等待 Wi-Fi 控制器空闲超时，强制继续退出。"); finish() }
                Task { @MainActor in await hotspot.waitUntilIdle(); await wifiRecovery.waitUntilIdle(); timeout.cancel(); finish() }
            }
            wifiControlLock.release(); ownsWiFiControl = false
        }
        // Let an in-flight Keychain and preferences write finish before the process exits.
        _ = await configSaveTask?.result
    }

    private func startPathMonitoring() {
        let monitor = NWPathMonitor()
        let generation = pathMonitorGeneration
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = PathSignature(path)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.started, !self.networkSleeping, self.pathMonitorGeneration == generation else { return }
                let pathChanged = self.lastPathSignature != signature
                self.lastPathSignature = signature
                self.internetStatus = signature.satisfied ? .pathAvailable : .pathUnavailable
                self.requestCheck(pathChanged: pathChanged)
            }
        }
        pathMonitor = monitor
        monitor.start(queue: pathQueue)
    }

    private func stopPathMonitoring() {
        pathMonitorGeneration &+= 1
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPathSignature = nil
    }

    private func updateStatusBarStatus() {
        if internetStatus != .sleeping, shouldPauseCampusSearchForHotspot(enabled: hotspot.enabled, phase: hotspot.phase) {
            statusBarStatus = .switchingToHotspot
        } else {
            statusBarStatus = .internet(internetStatus)
        }
    }

    private func clearOwnedHotspot() { ownedHotspotSSID = nil; ownedHotspotBSSID = nil; lastRequestedHotspotSSID = nil }

    private func enterCampusFallback() {
        consecutiveCampusFallbacks += 1
        fallbackUntil = .now.advanced(by: .seconds(fallbackCooldownSeconds(consecutiveFallbacks: consecutiveCampusFallbacks)))
        wifiRecovery.cancel(); startHotspotIfAllowed()
    }

    private func updateHotspotConfirmPolling() {
        guard hotspot.enabled && (hotspot.phase == .confirming || hotspot.phase == .joining) else { hotspotConfirmPollTask?.cancel(); hotspotConfirmPollTask = nil; return }
        guard hotspotConfirmPollTask == nil else { return }
        hotspotConfirmPollTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.started, self.hotspot.enabled, self.hotspot.phase == .confirming || self.hotspot.phase == .joining {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                if !Task.isCancelled && self.started { self.refreshNetworks() }
            }
            self?.hotspotConfirmPollTask = nil
        }
    }

    private func requestCheck(pathChanged: Bool = false, forceAuthentication: Bool = false) {
        guard started, !networkSleeping, lastPathSignature != nil else { return }
        refreshNetworks(pathChanged: pathChanged)
        recoverWiFiIfNeeded()
        Task {
            if forceAuthentication { await engine.checkNow() }
            else { await engine.request() }
        }
    }

    private func acquireWiFiControlIfNeeded() -> Bool {
        if ownsWiFiControl { return true }
        do {
            guard try wifiControlLock.tryAcquire() else {
                wifiControlIssue = .occupied; wifiRecoveryDetail = "其他应用正在控制 Wi‑Fi；请暂停 Sequoia Hotspot 后重试。"; return false
            }
            ownsWiFiControl = true; wifiControlIssue = nil; wifiRecoveryDetail = ""; return true
        } catch {
            wifiControlIssue = .unavailable; wifiRecoveryDetail = "无法获取 Wi‑Fi 控制权；请检查应用权限后重试。"; return false
        }
    }

    private func startHotspotIfAllowed() {
        guard started, lastPathSignature != nil, !networkSleeping, isLocationAuthorized, acquireWiFiControlIfNeeded(), !isWiredEthernet else { return }
        if let owned = activeHotspotSSID, networks.contains(where: { $0.ssid == owned && $0.ip != nil }) {
            if hotspot.enabled { hotspot.setEnabled(false) }
            wifiRecoveryDetail = "已连接热点，等待校园网恢复。"; return
        }
        let ssid = AppConstants.defaultCampusSSID, fallback = fallbackUntil.map { ContinuousClock.now < $0 } ?? false
        let allowed = maySelectCampus(networks: networks, permissionAuthorized: true, ownedHotspotSSID: activeHotspotSSID)
            || (fallback && selectNetwork(networks) != nil && networks.allSatisfy { $0.ssid.map { $0 == ssid } ?? ($0.bssid == nil && $0.ip == nil) })
        guard allowed else { return }
        if !hotspot.enabled { hotspot.setEnabled(true) }
        hotspot.networkAvailable(false)
    }

    private func recoverWiFiIfNeeded() {
        guard started, lastPathSignature != nil, !networkSleeping, acquireWiFiControlIfNeeded() else { return }
        guard !isWiredEthernet, isLocationAuthorized else { wifiRecovery.cancel(); hotspot.setEnabled(false); return }
        if let grace = wakeGraceUntil, ContinuousClock.now < grace { return }
        wakeGraceUntil = nil
        if let until = fallbackUntil {
            if ContinuousClock.now < until { startHotspotIfAllowed(); return }
            fallbackUntil = nil
            if (state.phase == .credentials || state.phase == .configError),
               hasCurrentAuthState, shouldFallbackForAuthentication(state, campus: selectNetwork(networks)) {
                enterCampusFallback()
                return
            }
        }
        if selectNetwork(networks) != nil { wifiRecovery.cancel(); hotspot.setEnabled(false); return }

        if shouldPauseCampusSearchForHotspot(enabled: hotspot.enabled, phase: hotspot.phase) {
            let linked = networks.filter { $0.ssid != nil || $0.bssid != nil || $0.ip != nil }
            let target = hotspot.requestedSSID ?? lastRequestedHotspotSSID
            if !linked.isEmpty && (target == nil || !linked.allSatisfy({ $0.ssid == target })) { hotspot.setEnabled(false) }
            else if hotspot.busy || (hotspotSearchStartedAt.map { ContinuousClock.now - $0 < .seconds(60) } ?? false) { return }
        }
        guard maySelectCampus(networks: networks, permissionAuthorized: true, ownedHotspotSSID: activeHotspotSSID) else {
            wifiRecovery.cancel(); hotspot.setEnabled(false)
            if networks.contains(where: { $0.ssid != nil }) { clearOwnedHotspot() }
            return
        }
        guard campusSearchTask == nil, wifiRecovery.canRequest else { return }
        if hotspot.enabled { hotspot.setEnabled(false) }
        let gen = engineSnapshot.read().generation
        campusSearchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.hotspot.waitUntilIdle(); self.campusSearchTask = nil
            let verified = self.activeHotspotSSID
            guard !Task.isCancelled, self.started, !self.networkSleeping, self.engineSnapshot.read().generation == gen,
                  self.fallbackUntil == nil, !self.isWiredEthernet,
                  maySelectCampus(networks: self.networks, permissionAuthorized: self.isLocationAuthorized, ownedHotspotSSID: verified) else { return }
            self.wifiRecovery.request(snapshot: self.engineSnapshot, ownedHotspotSSID: verified)
        }
    }

    @objc private func networkWillSleep() {
        guard started, !networkSleeping else { return }
        networkSleeping = true; wakeGraceTask?.cancel(); wakeGraceTask = nil; wakeGraceUntil = nil
        internetStatus = .sleeping
        hotspotConfirmPollTask?.cancel(); hotspotConfirmPollTask = nil; wifiRecovery.cancel(); campusSearchTask?.cancel()
        hotspot.suspend(); hotspot.setEnabled(false); fallbackUntil = nil; consecutiveCampusFallbacks = 0
        lastRequestedHotspotSSID = nil; hotspotSearchStartedAt = nil
        profileRecognizesHotspot = nil; profileLookupTime = nil; profileLookupGeneration &+= 1
        stopPathMonitoring()
        engineSnapshot.update(networks: [], permissionAuthorized: isLocationAuthorized, pathChanged: true)
    }

    @objc private func networkDidWake() {
        guard started, networkSleeping else { return }
        networkSleeping = false; consecutiveCampusFallbacks = 0; wakeGraceUntil = .now.advanced(by: .seconds(6))
        internetStatus = .waitingForPath
        // A new monitor reports its initial path even when the interfaces are unchanged after sleep.
        startPathMonitoring()
        wakeGraceTask?.cancel()
        wakeGraceTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            guard let self, self.started, !self.networkSleeping else { return }
            self.wakeGraceUntil = nil; self.requestCheck()
        }
    }

    func saveConfig(_ newConfig: AppConfig) async -> Result<String, AppError> {
        guard started else { return .failure(AppError(message: "应用正在退出，请重新打开后保存。")) }
        guard configSaveTask == nil else { return .failure(AppError(message: "设置正在保存，请稍后重试。")) }
        let store = self.store
        let task = Task.detached(priority: .userInitiated) { try store.saveConfig(newConfig) }
        configSaveTask = task
        defer { configSaveTask = nil }
        do {
            try await task.value
        } catch AppStore.StoreError.invalidConfig(let message) {
            return .failure(AppError(message: message))
        } catch is SecretStoreError {
            return .failure(AppError(message: "无法保存校园网密码。请解锁系统钥匙串并允许本应用访问后重试。"))
        } catch {
            return .failure(AppError(message: "无法保存设置，请重新打开应用后重试。"))
        }

        let credentialsChanged = newConfig.username.trimmingCharacters(in: .whitespacesAndNewlines) != config.username.trimmingCharacters(in: .whitespacesAndNewlines)
            || newConfig.password != config.password
        let retryBlockedCredentials = state.phase == .credentials && newConfig.launchAtLogin == config.launchAtLogin
        config = newConfig
        guard started else { return .success("设置已保存。") }

        let recheck = credentialsChanged || retryBlockedCredentials
        if recheck {
            consecutiveCampusFallbacks = 0; fallbackUntil = nil
            if hotspot.enabled { hotspot.setEnabled(false) }
            requestCheck(pathChanged: true, forceAuthentication: true)
        }
        if let launchIssue = syncLaunchAtLogin(enabled: newConfig.launchAtLogin) {
            return .failure(AppError(message: "设置已保存。\(launchIssue)"))
        }
        return .success(recheck ? "设置已保存，将重新确认校园网认证。" : "设置已保存。")
    }

    func openPortalPage() { NSWorkspace.shared.open(AppConstants.defaultCampusPortalPageURL) }
    func openLogsFolder() { try? ensurePrivateDirectory(store.paths.logs); NSWorkspace.shared.open(store.paths.logs) }

    var menuStatusRows: [(title: String, subtitle: String)] { [currentNetworkStatus, campusStatus, hotspotStatus, internetMenuStatus] }

    private var currentNetworkStatus: (title: String, subtitle: String) {
        if networkSleeping { return ("当前网络：系统休眠中", "无活跃 Wi‑Fi 连接，将自动搜索校园网") }
        if !isLocationAuthorized { return ("当前网络：需要定位权限", "请在“系统设置 → 隐私与安全性 → 定位服务”中允许本应用") }
        if lastPathSignature == nil { return ("当前网络：等待网络状态", "正在读取 macOS 网络路径。") }
        if isWiredEthernet { return ("当前网络：有线以太网", "已通过有线网络连接，暂停 Wi‑Fi 自动接管") }
        if let active = networks.first(where: { $0.ssid != nil || $0.bssid != nil || $0.ip != nil }) {
            let name = active.ssid ?? "未知 Wi‑Fi"
            let title = active.ip.map { "当前网络：\(name) (\($0))" } ?? "当前网络：\(name)（等待 IP）"
            let parts = ["接口 \(active.interfaceName)"] + (active.bssid.map { ["BSSID \($0)"] } ?? []) + (lastPathSignature?.isExpensive == true ? ["计费网络"] : [])
            return (title, parts.joined(separator: " · "))
        }
        let sub = wakeGraceUntil.flatMap { ContinuousClock.now < $0 ? "系统刚唤醒，等待系统自动重连（约 \(max(1, Int(($0 - ContinuousClock.now).components.seconds))) 秒）" : nil } ?? "无活跃 Wi‑Fi 连接，将自动搜索校园网"
        return ("当前网络：未连接", sub)
    }

    private var campusStatus: (title: String, subtitle: String) {
        let ssid = AppConstants.defaultCampusSSID
        if networkSleeping { return ("校园网：系统休眠中", "系统唤醒后重新检查校园 Wi‑Fi。") }
        if !isLocationAuthorized { return ("校园网：需要定位权限", "目标 SSID：\(ssid)（等待定位权限）") }
        if lastPathSignature == nil { return ("校园网：等待网络状态", "正在读取 macOS 网络路径。") }
        let campus = selectNetwork(networks)
        let isCurrent = hasCurrentAuthState
        let title = if campus == nil || isCurrent {
            "校园网：\(campusConnectionStatus(networks: networks, permissionAuthorized: isLocationAuthorized, state: state))"
        } else {
            "校园网：等待认证"
        }
        if let u = fallbackUntil, ContinuousClock.now < u { return (title, "暂缓尝试校园网（剩余 \(max(1, Int((u - ContinuousClock.now).components.seconds))) 秒）") }
        if campus == nil { return (title, wifiRecoveryDetail.isEmpty ? "目标 SSID：\(ssid)" : wifiRecoveryDetail) }
        if !isCurrent { return (title, "等待确认当前校园 Wi‑Fi 的认证状态。") }
        if state.checking { return (title, state.detail.isEmpty ? "正在检查校园网状态…" : state.detail) }
        if state.phase == .online {
            let p = (!state.route.isEmpty ? ["路由：\(routeLabel(state.route))"] : []) + (state.lastSuccess.map { ["上次确认 \(Self.timeFormatter.string(from: Date(timeIntervalSince1970: TimeInterval($0))))"] } ?? [])
            return (title, p.isEmpty ? "校园网会话正常" : p.joined(separator: " · "))
        }
        return (title, state.detail.isEmpty ? "等待触发认证" : state.detail)
    }

    private var hotspotStatus: (title: String, subtitle: String) {
        if !networkSleeping && lastPathSignature == nil { return ("个人热点：等待网络状态", "正在读取 macOS 网络路径。") }
        let expensive = lastPathSignature?.usesWiFi == true && lastPathSignature?.isExpensive == true
        let status = personalHotspotStatus(
            networks: networks, permissionAuthorized: isLocationAuthorized, ownedSSID: ownedHotspotSSID, ownedBSSID: ownedHotspotBSSID,
            sleeping: networkSleeping, controlIssue: wifiControlIssue, phase: hotspot.phase,
            recognizedHotspot: hotspotRecognition(profile: profileRecognizesHotspot, cachedMatch: hotspotIdentityCache.matching(networks: networks) != nil, pathExpensive: expensive)
        )
        let owned = networkSleeping ? nil : activeHotspotSSID
        let shownSSID = owned ?? (status == "已连接" ? networks.first(where: { $0.ssid != nil && $0.ssid != AppConstants.defaultCampusSSID })?.ssid : nil)
        let title = shownSSID.map { "个人热点：已连接（\($0)）" } ?? "个人热点：\(status)"
        let sub: String = if networkSleeping { "系统唤醒后重新检查个人热点。" }
            else if status == "无法识别" { "当前为非校园 Wi‑Fi，无法确认是否为个人热点" }
            else if hotspot.enabled { hotspot.status }
            else if let owned { "由本应用接管连接（\(owned)），将周期性探测校园网恢复" }
            else if selectNetwork(networks) != nil { "当前已连接校园网，待命" }
            else { wifiRecoveryDetail.isEmpty ? "校园网不可用时自动寻找同 Apple 账户热点" : wifiRecoveryDetail }
        return (title, sub)
    }

    private var internetMenuStatus: (title: String, subtitle: String) {
        ("互联网：\(internetStatus.title)", internetStatus.detail)
    }

    private func apply(state: AppState, context: AutoLoginEngine.UpdateContext) {
        self.state = state
        authStateContext = context
        if state.phase == .online { consecutiveCampusFallbacks = 0 }
        if shouldFallbackForAuthentication(state, campus: selectNetwork(networks)), fallbackUntil == nil { enterCampusFallback() }
    }

    private func refreshNetworks(pathChanged: Bool = false) {
        let refreshed = wifiMonitor.networks()
        if let pending = hotspot.requestedSSID ?? lastRequestedHotspotSSID, hotspot.busy || hotspot.enabled,
           let connected = refreshed.first(where: { $0.ssid == pending && $0.ip != nil && $0.bssid != nil }),
           lastPathSignature?.satisfied == true, lastPathSignature?.usesWiFi == true {
            ownedHotspotSSID = pending; ownedHotspotBSSID = connected.bssid
            lastRequestedHotspotSSID = nil
            if let bssid = connected.bssid { hotspotIdentityCache.remember(ssid: pending, bssid: bssid) }
            hotspot.networkAvailable(true)
        }
        let changed = networks != refreshed
        if changed { profileRecognizesHotspot = nil; profileLookupTime = nil; profileLookupGeneration &+= 1 }
        if isLocationAuthorized, profileLookupTime.map({ ContinuousClock.now - $0 >= .seconds(30) }) ?? true {
            profileLookupTime = .now; profileLookupGeneration &+= 1
            let token = profileLookupGeneration
            Task { @MainActor [weak self] in
                let result = await Task.detached { WiFiMonitor.personalHotspotProfile(networks: refreshed) }.value
                guard let self, self.started, !self.networkSleeping, token == self.profileLookupGeneration,
                      self.isLocationAuthorized, refreshed == self.networks else { return }
                self.profileRecognizesHotspot = result
            }
        }
        networks = refreshed
        if !maySelectCampus(networks: refreshed, permissionAuthorized: isLocationAuthorized, ownedHotspotSSID: activeHotspotSSID) {
            wifiRecovery.cancel(); if changed { campusAssociationFailures = 0 }
        }
        engineSnapshot.update(networks: networks, permissionAuthorized: isLocationAuthorized, pathChanged: pathChanged)
    }

    private func syncLaunchAtLogin(enabled: Bool) -> String? {
        let service = SMAppService.mainApp
        let status = service.status
        let settingsHint = "“系统设置 → 通用 → 登录项与扩展”"
        let updateIssue = "macOS 登录项未能更新，请在\(settingsHint)中检查本应用。"
        do {
            if enabled {
                if status == .enabled { return nil }
                if status != .requiresApproval { try service.register() }
                switch service.status {
                case .enabled: return nil
                case .requiresApproval: return "请在\(settingsHint)中允许本应用自动启动。"
                default: return updateIssue
                }
            }
            if status == .enabled || status == .requiresApproval { try service.unregister() }
        } catch {
            return updateIssue
        }
        return nil
    }

    func quit() { NSApp.terminate(nil) }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        permissionStatus = manager.authorizationStatus
        requestCheck()
    }
}
