import AppKit
import Foundation
import NetworkAutoCore

@MainActor
final class SettingsWindowController: NSWindowController {
    private let model: AppModel
    private let username = NSTextField()
    private let password = NSSecureTextField()
    private let launchAtLogin = NSButton(checkboxWithTitle: "登录 macOS 时自动启动", target: nil, action: nil)
    private let feedback = NSTextField(wrappingLabelWithString: "")
    private let saveButton = NSButton(title: "保存", target: nil, action: nil)

    init(model: AppModel) {
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 220), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "设置 — \(AppConstants.displayName)"
        window.identifier = NSUserInterfaceItemIdentifier(AppConstants.settingsWindowIdentifier)
        window.collectionBehavior = [.managed, .primary]; window.isReleasedWhenClosed = false; window.center()
        super.init(window: window)
        setupUI(in: window)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    private func setupUI(in window: NSWindow) {
        let accountLabel = NSTextField(labelWithString: "校园网账号")
        let passwordLabel = NSTextField(labelWithString: "校园网密码")
        accountLabel.setContentHuggingPriority(.required, for: .horizontal)
        passwordLabel.setContentHuggingPriority(.required, for: .horizontal)
        username.placeholderString = "学号 / 校园网账号"
        password.placeholderString = "保存在系统钥匙串"
        username.setAccessibilityLabel(accountLabel.stringValue)
        password.setAccessibilityLabel(passwordLabel.stringValue)
        let grid = NSGridView(views: [[accountLabel, username], [passwordLabel, password]])
        grid.rowSpacing = 10; grid.columnSpacing = 10; grid.column(at: 0).xPlacement = .trailing; grid.column(at: 1).xPlacement = .fill
        feedback.textColor = .secondaryLabelColor; feedback.font = .systemFont(ofSize: 12); feedback.maximumNumberOfLines = 2

        saveButton.target = self; saveButton.action = #selector(saveConfig)
        saveButton.keyEquivalent = "\r"; saveButton.bezelStyle = .rounded
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [spacer, saveButton]); buttons.alignment = .centerY

        let stack = NSStackView(views: [grid, launchAtLogin, feedback, buttons])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 14; stack.translatesAutoresizingMaskIntoConstraints = false
        guard let cv = window.contentView else { return }
        cv.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: cv.topAnchor, constant: 20), stack.leadingAnchor.constraint(equalTo: cv.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: cv.trailingAnchor, constant: -20), stack.bottomAnchor.constraint(lessThanOrEqualTo: cv.bottomAnchor, constant: -20),
            grid.widthAnchor.constraint(equalTo: stack.widthAnchor), feedback.widthAnchor.constraint(equalTo: stack.widthAnchor), buttons.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }

    override func showWindow(_ sender: Any?) {
        if saveButton.isEnabled {
            let c = model.config
            username.stringValue = c.username
            password.stringValue = c.password
            launchAtLogin.state = c.launchAtLogin ? .on : .off
            feedback.textColor = .secondaryLabelColor; feedback.stringValue = ""
        }
        super.showWindow(sender); window?.deminiaturize(sender); window?.makeKeyAndOrderFront(sender); NSApp.activate(ignoringOtherApps: true)
    }

    private var draftConfig: AppConfig {
        AppConfig(username: username.currentEditor()?.string ?? username.stringValue,
                  password: password.currentEditor()?.string ?? password.stringValue,
                  launchAtLogin: launchAtLogin.state == .on)
    }

    @objc private func saveConfig() {
        guard saveButton.isEnabled else { return }
        let draft = draftConfig
        saveButton.isEnabled = false
        feedback.textColor = .secondaryLabelColor; feedback.stringValue = "正在保存…"
        Task {
            defer { saveButton.isEnabled = true }
            switch await model.saveConfig(draft) {
            case .success(let message):
                feedback.textColor = .systemGreen
                feedback.stringValue = draftConfig == draft ? message : "\(message) 当前编辑尚未保存。"
            case .failure(let error):
                feedback.textColor = .systemRed; feedback.stringValue = error.message
            }
        }
    }
}
