import AppKit
import CoreLocation
import Foundation
import HotspotCore
import Network
import NetworkAutoCore
import ServiceManagement
import UserNotifications

@MainActor
final class AppModel: NSObject, @preconcurrency CLLocationManagerDelegate {
    static let shared = AppModel()

    private(set) var config: AppConfig, state: AppState, permissionStatus: CLAuthorizationStatus
    private(set) var networks: [WiFiNetwork] = []
    var internetStatus: InternetStatus { internetMonitor.status }
    var onInternetStatusChange: ((InternetStatus) -> Void)?

    private let store = AppStore(), locationManager = CLLocationManager()
    private lazy var logger = LogStore(paths: store.paths)
    private let wifiMonitor = WiFiMonitor(), wifiRecovery = WiFiRecovery(), wifiControlLock = WiFiControlLock()
    private let hotspot = HotspotController(discovery: RemoteHotspotDiscovery(), joiner: WiFiJoiner())
    private let hotspotIdentityCache = HotspotIdentityCache(), engineSnapshot = EngineSnapshot()
    private let pathMonitor = NWPathMonitor(), pathQueue = DispatchQueue(label: "com.nowaywastaken.networkauto.path")
    private let internetMonitor = ClashConnectivityMonitor()

    private var ownsWiFiControl = false, wifiControlIssue: WiFiControlIssue?, networkSleeping = false
    private var ownedHotspotSSID: String?, ownedHotspotBSSID: String?, lastRequestedHotspotSSID: String?
    private var hotspotSearchStartedAt: ContinuousClock.Instant?, hotspotConfirmPollTask: Task<Void, Never>?
    private var profileRecognizesHotspot: Bool?, profileLookupGeneration: UInt = 0, profileLookupTime: ContinuousClock.Instant?
    private var campusAssociationFailures = 0, consecutiveCampusFallbacks = 0
    private var fallbackUntil: ContinuousClock.Instant?, wakeGraceUntil: ContinuousClock.Instant?, wakeGraceTask: Task<Void, Never>?
    private var lastPathSignature: PathSignature?, campusSearchTask: Task<Void, Never>?, connectivityTimer: Timer?
    private var lastReportedInternetStatus: InternetStatus = .unknown, wifiRecoveryDetail = ""

    private static let timeFormatter: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN"); f.dateFormat = "HH:mm:ss"; return f }()
    private lazy var engine = AutoLoginEngine(store: store, logger: logger, snapshot: engineSnapshot, onUpdate: { [weak self] state, notify, gen in
        Task { @MainActor [weak self] in
            guard let self, self.engineSnapshot.read().generation == gen || !state.checking else { return }
            self.apply(state: state, shouldNotify: notify)
        }
    })

    private var started: Bool { connectivityTimer != nil }
    private var isLocationAuthorized: Bool { permissionStatus == .authorized }
    private var isWiredEthernet: Bool { lastPathSignature?.satisfied == true && lastPathSignature?.usesEthernet == true }
    private var activeHotspotSSID: String? { verifiedHotspotSSID(ownedHotspotSSID, bssid: ownedHotspotBSSID, networks: networks) }

    override private init() {
        self.config = (try? store.config().get()) ?? .default
        self.state = store.loadState()
        self.permissionStatus = locationManager.authorizationStatus
        super.init()
        locationManager.delegate = self
    }

    func start() {
        guard !started else { return }
        state.phase = .idle; state.detail = ""
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
        syncLaunchAtLogin(enabled: config.launchAtLogin)
        internetMonitor.configure(overrideAddress: config.clashControllerAddress)

        hotspot.changed = { [weak self] in
            guard let self else { return }
            if let req = self.hotspot.requestedSSID { self.lastRequestedHotspotSSID = req }
            if self.hotspot.enabled { self.hotspotSearchStartedAt = self.hotspotSearchStartedAt ?? .now; self.wifiRecoveryDetail = self.hotspot.status }
            else { self.hotspotSearchStartedAt = nil }
            self.updateHotspotConfirmPolling()
        }
        wifiRecovery.onResult = { [weak self] result in
            guard let self else { return }
            self.refreshNetworks()
            switch result {
            case .connected:
                self.campusAssociationFailures = 0; self.clearOwnedHotspot()
                self.wifiRecoveryDetail = "已连接校园 Wi‑Fi，正在检查校园网登录。"; Task { await self.engine.request() }
            case .absent:
                self.campusAssociationFailures = 0
                self.wifiRecoveryDetail = "未发现校园网（\(self.config.trimmedSSID)），正在查找个人热点。"; self.startHotspotIfAllowed()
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

        internetMonitor.onChange = { [weak self] status, _ in
            guard let self else { return }
            self.engineSnapshot.updateConnectivity(status.isConnected)
            guard self.lastReportedInternetStatus != status else { return }
            self.lastReportedInternetStatus = status
            self.onInternetStatusChange?(status)
            if status == .dnsStalled || status == .offline { Task { await self.engine.request() } }
            self.recoverWiFiIfNeeded()
        }
        internetMonitor.start()

        pathMonitor.pathUpdateHandler = { [weak self] path in
            let sig = PathSignature(path)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let prev = self.lastPathSignature; self.lastPathSignature = sig
                if prev != sig || self.networks != self.wifiMonitor.networks() || !sig.satisfied {
                    self.engineSnapshot.invalidateNetwork(); self.internetMonitor.reset(networkAvailable: sig.satisfied)
                }
                self.requestCheck()
            }
        }
        pathMonitor.start(queue: pathQueue)

        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in Task { @MainActor [weak self] in self?.requestCheck() } }
        timer.tolerance = 3; RunLoop.main.add(timer, forMode: .common); connectivityTimer = timer

        permissionStatus = locationManager.authorizationStatus
        if permissionStatus == .notDetermined {
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.locationManager.requestWhenInUseAuthorization() }
        }
        refreshNetworks()
        Task { await engine.start() }

        if case .failure = store.effectiveConfig() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, case .failure = self.store.effectiveConfig() else { return }
                (NSApp.delegate as? AppDelegate)?.openSettingsWindow()
            }
        }
    }

    func stop() async {
        guard started else { return }
        connectivityTimer?.invalidate(); connectivityTimer = nil
        wakeGraceTask?.cancel(); wakeGraceTask = nil; hotspotConfirmPollTask?.cancel(); hotspotConfirmPollTask = nil
        internetMonitor.stop(); NSWorkspace.shared.notificationCenter.removeObserver(self)
        pathMonitor.cancel(); wifiRecovery.cancel(); campusSearchTask?.cancel()
        hotspot.setEnabled(false); wifiMonitor.stop()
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

    func requestCheck() { refreshNetworks(); recoverWiFiIfNeeded(); Task { await engine.request() } }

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
        let ssid = config.trimmedSSID, fallback = fallbackUntil.map { ContinuousClock.now < $0 } ?? false
        let allowed = maySelectCampus(networks: networks, permissionAuthorized: true, ownedHotspotSSID: activeHotspotSSID)
            || (fallback && selectNetwork(networks, campusSSID: ssid) != nil && networks.allSatisfy { $0.ssid.map { $0 == ssid } ?? ($0.bssid == nil && $0.ip == nil) })
        guard allowed else { return }
        if !hotspot.enabled { hotspot.setEnabled(true) }
        hotspot.networkAvailable(false)
    }

    private func recoverWiFiIfNeeded() {
        guard started, lastPathSignature != nil, !networkSleeping, acquireWiFiControlIfNeeded() else { return }
        guard !isWiredEthernet, isLocationAuthorized else { wifiRecovery.cancel(); hotspot.setEnabled(false); return }
        if let grace = wakeGraceUntil, ContinuousClock.now < grace { return }
        wakeGraceUntil = nil
        if let until = fallbackUntil, ContinuousClock.now < until { startHotspotIfAllowed(); return }
        fallbackUntil = nil
        if selectNetwork(networks, campusSSID: config.trimmedSSID) != nil { wifiRecovery.cancel(); hotspot.setEnabled(false); return }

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
            self.wifiRecovery.request(snapshot: self.engineSnapshot, ownedHotspotSSID: verified, campusSSID: self.config.trimmedSSID)
        }
    }

    @objc private func networkWillSleep() {
        networkSleeping = true; wakeGraceTask?.cancel(); wakeGraceTask = nil; wakeGraceUntil = nil
        hotspotConfirmPollTask?.cancel(); hotspotConfirmPollTask = nil; wifiRecovery.cancel(); campusSearchTask?.cancel()
        hotspot.suspend(); hotspot.setEnabled(false); fallbackUntil = nil; consecutiveCampusFallbacks = 0
        lastRequestedHotspotSSID = nil; hotspotSearchStartedAt = nil; lastPathSignature = nil
        engineSnapshot.invalidateNetwork(); internetMonitor.setSuspended(true)
    }

    @objc private func networkDidWake() {
        networkSleeping = false; consecutiveCampusFallbacks = 0; wakeGraceUntil = .now.advanced(by: .seconds(6))
        wakeGraceTask?.cancel()
        wakeGraceTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            guard let self, self.started, !self.networkSleeping else { return }
            self.wakeGraceUntil = nil; self.requestCheck()
        }
        engineSnapshot.invalidateNetwork(); internetMonitor.setSuspended(false)
        internetMonitor.reset(networkAvailable: pathMonitor.currentPath.status == .satisfied); requestCheck()
    }

    func saveConfig(_ newConfig: AppConfig) -> Result<String, AppError> {
        if let err = newConfig.validationError() { return .failure(AppError(message: err)) }
        do {
            try store.saveConfig(newConfig); config = newConfig
            syncLaunchAtLogin(enabled: newConfig.launchAtLogin); internetMonitor.configure(overrideAddress: newConfig.clashControllerAddress)
            consecutiveCampusFallbacks = 0; fallbackUntil = nil; hotspot.setEnabled(false)
            engineSnapshot.invalidateNetwork(); refreshNetworks(); recoverWiFiIfNeeded()
            Task { await engine.checkNow() }
            return .success("配置已保存（密码已安全存储于钥匙串），正在重新检测…")
        } catch { return .failure(AppError(message: "保存失败：\(error.localizedDescription)")) }
    }

    func openPortalPage() { NSWorkspace.shared.open(config.portalPageURL) }
    func openLogsFolder() { try? ensurePrivateDirectory(store.paths.logs); NSWorkspace.shared.open(store.paths.logs) }
    func copyDiagnosticsToPasteboard() { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(diagnosticSummary(), forType: .string) }

    var menuStatusRows: [(title: String, subtitle: String)] { [currentNetworkStatus, campusStatus, hotspotStatus, internetMenuStatus] }

    private var currentNetworkStatus: (title: String, subtitle: String) {
        if networkSleeping { return ("当前网络：系统休眠中", "无活跃 Wi‑Fi 连接，将自动搜索校园网") }
        if !isLocationAuthorized { return ("当前网络：需要定位权限", "请在“系统设置 → 隐私与安全性 → 定位服务”中允许本应用") }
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
        let title = "校园网：\(campusConnectionStatus(networks: networks, permissionAuthorized: isLocationAuthorized, state: state, campusSSID: config.trimmedSSID))"
        if !isLocationAuthorized { return (title, "目标 SSID：\(config.trimmedSSID)（等待定位权限）") }
        if let u = fallbackUntil, ContinuousClock.now < u { return (title, "校园网暂不可用，已切换等待冷却（剩余 \(max(1, Int((u - ContinuousClock.now).components.seconds))) 秒）") }
        if state.checking { return (title, state.detail.isEmpty ? "正在检查校园网状态…" : state.detail) }
        if state.phase == .online {
            let p = (!state.route.isEmpty ? ["路由：\(routeLabel(state.route))"] : []) + (state.lastSuccess.map { ["上次确认 \(Self.timeFormatter.string(from: Date(timeIntervalSince1970: TimeInterval($0))))"] } ?? [])
            return (title, p.isEmpty ? "校园网会话正常" : p.joined(separator: " · "))
        }
        if selectNetwork(networks, campusSSID: config.trimmedSSID) == nil { return (title, wifiRecoveryDetail.isEmpty ? "目标 SSID：\(config.trimmedSSID)" : wifiRecoveryDetail) }
        return (title, state.detail.isEmpty ? "等待触发认证" : state.detail)
    }

    private var hotspotStatus: (title: String, subtitle: String) {
        let expensive = lastPathSignature?.usesWiFi == true && lastPathSignature?.isExpensive == true
        let status = personalHotspotStatus(
            networks: networks, permissionAuthorized: isLocationAuthorized, ownedSSID: ownedHotspotSSID, ownedBSSID: ownedHotspotBSSID,
            sleeping: networkSleeping, controlIssue: wifiControlIssue, phase: hotspot.phase,
            recognizedHotspot: hotspotRecognition(profile: profileRecognizesHotspot, cachedMatch: hotspotIdentityCache.matching(networks: networks) != nil, pathExpensive: expensive),
            campusSSID: config.trimmedSSID
        )
        let owned = activeHotspotSSID
        let shownSSID = owned ?? (status == "已连接" ? networks.first(where: { $0.ssid != nil && $0.ssid != config.trimmedSSID })?.ssid : nil)
        let title = shownSSID.map { "个人热点：已连接（\($0)）" } ?? "个人热点：\(status)"
        let sub: String = if status == "无法识别" { "当前为非校园 Wi‑Fi，无法确认是否为个人热点" }
            else if hotspot.enabled { hotspot.status }
            else if let owned { "由本应用接管连接（\(owned)），将周期性探测校园网恢复" }
            else if selectNetwork(networks, campusSSID: config.trimmedSSID) != nil { "当前已连接校园网，待命" }
            else { wifiRecoveryDetail.isEmpty ? "校园网不可用时自动寻找同 Apple 账户热点" : wifiRecoveryDetail }
        return (title, sub)
    }

    private var internetMenuStatus: (title: String, subtitle: String) {
        let diag = internetMonitor.diagnostics
        let parts = [diag.sourceDescription] + ((internetStatus == .online ? diag.lastVerifiedAt : nil).map { ["更新于 \(Self.timeFormatter.string(from: $0))"] } ?? [])
        return ("互联网：\(internetStatus.title)", parts.joined(separator: " · "))
    }

    func diagnosticSummary() -> String {
        let info = Bundle.main.infoDictionary, diag = internetMonitor.diagnostics, logs = logger.recentEntries(limit: 12)
        let netLines = networks.isEmpty ? ["(无 Wi-Fi 接口信息)"] : networks.map { "  - \($0.interfaceName): ssid=\($0.ssid ?? "nil"), bssid=\($0.bssid ?? "nil"), ip=\($0.ip ?? "nil")" }
        let rows = menuStatusRows.map { "\($0.title) | \($0.subtitle)" }.joined(separator: "\n")
        return """
        === \(AppConstants.displayName) 诊断信息 ===
        版本：\(info?["CFBundleShortVersionString"] as? String ?? "unknown") (\(info?["CFBundleVersion"] as? String ?? "unknown"))
        时间：\(ISO8601DateFormatter().string(from: Date()))
        定位权限：\(permissionStatus.rawValue) (authorized=\(isLocationAuthorized))
        配置摘要：ssid=\(config.trimmedSSID), loginURL=\(config.loginURLString), launchAtLogin=\(config.launchAtLogin), clashOverride=\(config.clashControllerAddress.isEmpty ? "auto" : config.clashControllerAddress)
        \(rows)
        Clash 控制器：\(diag.endpointDescription ?? "未连接")
        网络路径：\(lastPathSignature.map { "satisfied=\($0.satisfied), wifi=\($0.usesWiFi), ethernet=\($0.usesEthernet), expensive=\($0.isExpensive), ifaces=\($0.interfaces)" } ?? "未就绪")
        Wi-Fi 接口：
        \(netLines.joined(separator: "\n"))
        最近日志：
        \(logs.isEmpty ? "  (本次运行暂无新日志)" : logs.map { "  \($0)" }.joined(separator: "\n"))
        """
    }

    private func apply(state: AppState, shouldNotify: Bool) {
        self.state = state
        if state.phase == .online { consecutiveCampusFallbacks = 0 }
        if shouldFallbackForAuthentication(state, campus: selectNetwork(networks, campusSSID: config.trimmedSSID)), fallbackUntil == nil { enterCampusFallback() }
        if shouldNotify {
            let content = UNMutableNotificationContent(); content.title = AppConstants.displayName; content.body = state.detail
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "failure-\(Date().timeIntervalSince1970)", content: content, trigger: nil))
        }
    }

    private func refreshNetworks() {
        let refreshed = wifiMonitor.networks()
        if let pending = hotspot.requestedSSID ?? lastRequestedHotspotSSID, hotspot.busy || hotspot.enabled,
           let connected = refreshed.first(where: { $0.ssid == pending && $0.ip != nil && $0.bssid != nil }),
           pathMonitor.currentPath.status == .satisfied, pathMonitor.currentPath.usesInterfaceType(.wifi) {
            ownedHotspotSSID = pending; ownedHotspotBSSID = connected.bssid
            if let bssid = connected.bssid { hotspotIdentityCache.remember(ssid: pending, bssid: bssid) }
            hotspot.networkAvailable(true)
        }
        let changed = networks != refreshed
        if changed { profileRecognizesHotspot = nil; profileLookupTime = nil; profileLookupGeneration &+= 1; internetMonitor.reset() }
        if isLocationAuthorized, profileLookupTime.map({ ContinuousClock.now - $0 >= .seconds(30) }) ?? true {
            profileLookupTime = .now; profileLookupGeneration &+= 1
            let token = profileLookupGeneration, campusSSID = config.trimmedSSID
            Task { @MainActor [weak self] in
                let result = await Task.detached { WiFiMonitor.personalHotspotProfile(networks: refreshed, campusSSID: campusSSID) }.value
                guard let self, token == self.profileLookupGeneration, self.isLocationAuthorized, refreshed == self.networks else { return }
                self.profileRecognizesHotspot = result
            }
        }
        networks = refreshed
        if !maySelectCampus(networks: refreshed, permissionAuthorized: isLocationAuthorized, ownedHotspotSSID: activeHotspotSSID) {
            wifiRecovery.cancel(); if changed { campusAssociationFailures = 0 }
        }
        engineSnapshot.update(networks: networks, permissionAuthorized: isLocationAuthorized)
    }

    private func syncLaunchAtLogin(enabled: Bool) {
        if enabled { if SMAppService.mainApp.status != .enabled { try? SMAppService.mainApp.register() } }
        else if SMAppService.mainApp.status == .enabled { try? SMAppService.mainApp.unregister() }
    }

    func quit() { NSApp.terminate(nil) }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { permissionStatus = locationManager.authorizationStatus; refreshNetworks(); requestCheck() }
}
