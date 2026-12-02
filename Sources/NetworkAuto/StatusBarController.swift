import AppKit
import Foundation
import Symbols

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let model: AppModel, item = NSStatusBar.system.statusItem(withLength: 28), icon = NSImageView(frame: .zero), menu = NSMenu()
    private var menuRefreshTimer: Timer?, statusItems: [NSMenuItem] = []

    init(model: AppModel) {
        self.model = model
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
        updateIcon(for: model.statusBarStatus, animated: false)
        menu.delegate = self; menu.autoenablesItems = false; item.menu = menu
        model.onStatusBarStatusChange = { [weak self] status in
            self?.updateIcon(for: status, animated: true)
        }
    }

    func stop() {
        menuRefreshTimer?.invalidate(); menuRefreshTimer = nil; model.onStatusBarStatusChange = nil; icon.removeAllSymbolEffects()
        let key = item.autosaveName.map { "NSStatusItem Preferred Position \($0)" }
        let position = key.flatMap { UserDefaults.standard.object(forKey: $0) }
        NSStatusBar.system.removeStatusItem(item)
        if let key, let position { UserDefaults.standard.set(position, forKey: key) }
    }

    private func updateIcon(for status: StatusBarStatus, animated: Bool) {
        let name: String, label: String
        switch status {
        case .switchingToHotspot:
            name = "arrow.triangle.2.circlepath"
            label = "正在切换到个人热点"
        case .internet(let internet):
            name = switch internet {
            case .waitingForPath: "hourglass"
            case .pathAvailable: "network"
            case .pathUnavailable: "network.slash"
            case .sleeping: "moon.zzz"
            }
            label = "互联网：\(internet.title)"
        }
        item.button?.setAccessibilityLabel(label)
        let base = NSImage(systemSymbolName: name, accessibilityDescription: label) ?? NSImage(size: NSSize(width: 17, height: 17))
        let img = base.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 17, weight: .regular).applying(.preferringHierarchical())) ?? base
        icon.removeAllSymbolEffects()
        if animated { icon.setSymbolImage(img, contentTransition: .replace.upUp.byLayer) } else { icon.image = img }
        switch status {
        case .switchingToHotspot: icon.addSymbolEffect(.rotate, options: .repeating)
        case .internet(.pathUnavailable): icon.addSymbolEffect(.pulse, options: .repeating)
        case .internet: break
        }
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
        menu.addItem(.separator())
        action("设置…", #selector(openSettings), key: ",", sym: "gearshape")
        action("退出", #selector(quit), key: "q", sym: "power")
        refreshMenu()
    }

    @objc private func openPortalPage() { model.openPortalPage() }
    @objc private func openLogsFolder() { model.openLogsFolder() }
    @objc private func openSettings() { (NSApp.delegate as? AppDelegate)?.openSettingsWindow() }
    @objc private func quit() { model.quit() }
}
