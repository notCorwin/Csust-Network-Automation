import AppKit
import Foundation
import NetworkAutoCore
import Symbols

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let model: AppModel, item = NSStatusBar.system.statusItem(withLength: 28), icon = NSImageView(frame: .zero), menu = NSMenu()
    private var menuRefreshTimer: Timer?, statusItems: [NSMenuItem] = [], online: Bool

    init(model: AppModel) {
        self.model = model; self.online = model.internetStatus.isConnected
        super.init()
        item.autosaveName = "NetworkAuto"
        guard let button = item.button else { return }
        button.window?.title = "NetworkAuto"; button.image = nil
        icon.translatesAutoresizingMaskIntoConstraints = false; icon.imageScaling = .scaleProportionallyUpOrDown
        button.addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: button.centerXAnchor), icon.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 20), icon.heightAnchor.constraint(equalToConstant: 20)
        ])
        updateIcon(connected: online, animated: false)
        menu.delegate = self; menu.autoenablesItems = false; item.menu = menu
        button.setAccessibilityLabel(online ? "互联网已连接" : "互联网未连接")
        model.onInternetStatusChange = { [weak self] status in
            guard let self else { return }
            if self.online != status.isConnected { self.online = status.isConnected; self.updateIcon(connected: status.isConnected, animated: true) }
            self.item.button?.setAccessibilityLabel("互联网：\(status.title)")
        }
    }

    func stop() {
        menuRefreshTimer?.invalidate(); menuRefreshTimer = nil; model.onInternetStatusChange = nil; icon.removeAllSymbolEffects()
        let key = item.autosaveName.map { "NSStatusItem Preferred Position \($0)" }
        let position = key.flatMap { UserDefaults.standard.object(forKey: $0) }
        NSStatusBar.system.removeStatusItem(item)
        if let key, let position { UserDefaults.standard.set(position, forKey: key) }
    }

    private func updateIcon(connected: Bool, animated: Bool) {
        let name = connected ? "network" : "network.slash"
        let base = NSImage(systemSymbolName: name, accessibilityDescription: name) ?? NSImage(size: NSSize(width: 17, height: 17))
        let img = base.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 17, weight: .regular).applying(.preferringHierarchical())) ?? base
        if animated { icon.setSymbolImage(img, contentTransition: .replace.upUp.byLayer) } else { icon.image = img }
        icon.removeAllSymbolEffects()
        if !connected { icon.addSymbolEffect(.pulse, options: .repeating) }
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshMenu()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refreshMenu() } }
        timer.tolerance = 0.1; RunLoop.main.add(timer, forMode: .common); menuRefreshTimer = timer
    }

    func menuDidClose(_ menu: NSMenu) { menuRefreshTimer?.invalidate(); menuRefreshTimer = nil }

    private func refreshMenu() {
        for (item, row) in zip(statusItems, model.menuStatusRows) { item.title = row.title; item.subtitle = row.subtitle; item.toolTip = row.subtitle }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        func action(_ title: String, _ sel: Selector, key: String = "", sym: String) {
            let i = menu.addItem(withTitle: title, action: sel, keyEquivalent: key)
            i.target = self; i.isEnabled = true; i.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
        }
        menu.removeAllItems()
        menu.addItem(.sectionHeader(title: "网络状态"))
        statusItems = ["wifi", "building.columns", "personalhotspot", "globe"].map { sym in
            let i = menu.addItem(withTitle: "", action: nil, keyEquivalent: "")
            i.isEnabled = false; i.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil); return i
        }
        menu.addItem(.separator())
        action("打开校园网登录页", #selector(openPortalPage), sym: "safari")
        action("打开日志目录", #selector(openLogsFolder), sym: "doc.text.magnifyingglass")
        action("复制诊断信息", #selector(copyDiagnostics), sym: "doc.on.clipboard")
        menu.addItem(.separator())
        action("设置…", #selector(openSettings), key: ",", sym: "gearshape")
        action("退出", #selector(quit), key: "q", sym: "power")
        refreshMenu()
    }

    @objc private func openPortalPage() { model.openPortalPage() }
    @objc private func openLogsFolder() { model.openLogsFolder() }
    @objc private func copyDiagnostics() { model.copyDiagnosticsToPasteboard() }
    @objc private func openSettings() { (NSApp.delegate as? AppDelegate)?.openSettingsWindow() }
    @objc private func quit() { model.quit() }
}
