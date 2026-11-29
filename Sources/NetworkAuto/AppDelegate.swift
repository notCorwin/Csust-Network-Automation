import AppKit
import Foundation
import NetworkAutoCore
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var instanceLock: AppInstanceLock?, statusBar: StatusBarController?, settingsWindow: SettingsWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        NotificationCenter.default.addObserver(self, selector: #selector(windowVisibilityChanged), name: NSWindow.willCloseNotification, object: nil)
        if CommandLine.arguments.contains("--unregister") { try? SMAppService.mainApp.unregister(); NSApp.terminate(nil); return }
        do {
            let paths = AppPaths()
            try ensurePrivateDirectory(paths.data)
            instanceLock = try AppInstanceLock(path: paths.data.appendingPathComponent("run.lock"))
        } catch AppInstanceLockError.alreadyRunning {
            NSLog("\(AppConstants.displayName) 已在运行，退出重复实例。")
            showStartupError("\(AppConstants.displayName) 已经在运行。请使用菜单栏中的现有图标。"); NSApp.terminate(nil); return
        } catch {
            NSLog("无法取得 \(AppConstants.displayName) 运行锁：%@", error.localizedDescription)
            showStartupError("无法启动 \(AppConstants.displayName)：\(error.localizedDescription)"); NSApp.terminate(nil); return
        }
        NSApp.setActivationPolicy(.accessory)
        AppModel.shared.start()
        statusBar = StatusBarController(model: AppModel.shared)
        updateActivationPolicy()
        if let path = ProcessInfo.processInfo.environment["NETWORK_AUTO_READY_FILE"], !path.isEmpty {
            FileManager.default.createFile(atPath: path, contents: Data())
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor in await AppModel.shared.stop(); sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        statusBar?.stop(); statusBar = nil
    }

    func openSettingsWindow() {
        settingsWindow = settingsWindow ?? SettingsWindowController(model: .shared)
        NSApp.setActivationPolicy(.regular)
        settingsWindow?.showWindow(nil)
    }

    @objc private func windowVisibilityChanged() { DispatchQueue.main.async { [weak self] in self?.updateActivationPolicy() } }

    private func updateActivationPolicy() {
        NSApp.setActivationPolicy((settingsWindow?.window?.isVisible == true || NSApp.modalWindow?.isVisible == true) ? .regular : .accessory)
    }

    private func setupMainMenu() {
        func submenu(_ title: String, _ items: [(String, Selector?, String)]) -> NSMenuItem {
            let m = NSMenu(title: title)
            for (t, sel, k) in items { if let sel { m.addItem(withTitle: t, action: sel, keyEquivalent: k) } else { m.addItem(.separator()) } }
            let i = NSMenuItem(); i.submenu = m; return i
        }
        let main = NSMenu()
        main.addItem(submenu("", [("退出 \(AppConstants.displayName)", #selector(NSApplication.terminate(_:)), "q")]))
        main.addItem(submenu("编辑", [
            ("撤销", Selector(("undo:")), "z"), ("重做", Selector(("redo:")), "Z"), ("", nil, ""),
            ("剪切", #selector(NSText.cut(_:)), "x"), ("拷贝", #selector(NSText.copy(_:)), "c"),
            ("粘贴", #selector(NSText.paste(_:)), "v"), ("全选", #selector(NSText.selectAll(_:)), "a")
        ]))
        main.addItem(submenu("窗口", [("关闭窗口", #selector(NSWindow.performClose(_:)), "w")]))
        NSApp.mainMenu = main
    }

    private func showStartupError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = AppConstants.displayName; alert.informativeText = message; alert.addButton(withTitle: "好")
        NSApp.setActivationPolicy(.regular); alert.layout()
        let w = alert.window; w.center()
        if let s = w.screen { w.setFrameOrigin(NSPoint(x: w.frame.minX, y: s.visibleFrame.midY - w.frame.height / 2)) }
        w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); alert.runModal(); updateActivationPolicy()
    }
}

@main
enum NetworkAutoApp {
    @MainActor static func main() { let app = NSApplication.shared; let delegate = AppDelegate(); app.delegate = delegate; app.run() }
}
