import AppKit
import Foundation
import NetworkAutoCore

@MainActor
final class SettingsWindowController: NSWindowController {
    private let model: AppModel
    private let fields: [NSTextField] = [NSTextField(), NSSecureTextField(), NSTextField(), NSTextField(), NSTextField()]
    private let launchAtLogin = NSButton(checkboxWithTitle: "开机自动启动", target: nil, action: nil)
    private let feedback = NSTextField(wrappingLabelWithString: "")

    init(model: AppModel) {
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 330), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "设置 — \(AppConstants.displayName)"
        window.identifier = NSUserInterfaceItemIdentifier(AppConstants.settingsWindowIdentifier)
        window.collectionBehavior = [.managed, .primary]; window.isReleasedWhenClosed = false; window.center()
        super.init(window: window)
        setupUI(in: window)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    private func setupUI(in window: NSWindow) {
        let meta = [
            ("校园网账号：", "学号 / 校园网账号", "校园网账号"),
            ("校园网密码：", "密码（加密保存在系统钥匙串）", "校园网密码"),
            ("校园网 SSID：", AppConstants.defaultCampusSSID, "校园网 Wi-Fi 名称"),
            ("认证接口地址：", AppConstants.defaultCampusLoginURL.absoluteString, "校园网认证接口地址"),
            ("Clash 控制器：", "留空自动发现，或填 Socket 路径 / http://127.0.0.1:9097", "Clash 控制器地址")
        ]
        let rows: [[NSView]] = zip(meta, fields).map { m, field in
            let label = NSTextField(labelWithString: m.0)
            label.alignment = .right; label.setContentHuggingPriority(.required, for: .horizontal)
            field.placeholderString = m.1; field.setAccessibilityLabel(m.2)
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 310).isActive = true
            return [label, field]
        }
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 10; grid.columnSpacing = 10; grid.column(at: 0).xPlacement = .trailing; grid.column(at: 1).xPlacement = .fill
        feedback.textColor = .secondaryLabelColor; feedback.font = .systemFont(ofSize: 12); feedback.maximumNumberOfLines = 2

        let reset = NSButton(title: "恢复默认地址", target: self, action: #selector(resetDefaults))
        let save = NSButton(title: "保存", target: self, action: #selector(saveConfig))
        save.keyEquivalent = "\r"; save.bezelStyle = .rounded
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [reset, spacer, save]); buttons.alignment = .centerY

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
        let c = model.config
        for (f, v) in zip(fields, [c.username, c.password, c.campusSSID, c.loginURLString, c.clashControllerAddress]) { f.stringValue = v }
        launchAtLogin.state = c.launchAtLogin ? .on : .off
        feedback.textColor = .secondaryLabelColor; feedback.stringValue = ""
        super.showWindow(sender); window?.deminiaturize(sender); window?.makeKeyAndOrderFront(sender); NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func resetDefaults() {
        fields[2].stringValue = AppConstants.defaultCampusSSID
        fields[3].stringValue = AppConstants.defaultCampusLoginURL.absoluteString
        fields[4].stringValue = ""
        feedback.textColor = .secondaryLabelColor; feedback.stringValue = "已填入默认地址，点击“保存”生效。"
    }

    @objc private func saveConfig() {
        let draft = AppConfig(username: fields[0].stringValue, password: fields[1].stringValue, campusSSID: fields[2].stringValue,
                              loginURLString: fields[3].stringValue, launchAtLogin: launchAtLogin.state == .on, clashControllerAddress: fields[4].stringValue)
        switch model.saveConfig(draft) {
        case .success(let msg): feedback.textColor = .systemGreen; feedback.stringValue = msg
        case .failure(let err): feedback.textColor = .systemRed; feedback.stringValue = err.message
        }
    }
}
