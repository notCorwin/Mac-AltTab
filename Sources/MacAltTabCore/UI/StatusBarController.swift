import AppKit
import Combine
import Foundation

/// Manages the menu bar status icon and dropdown menu.
@MainActor
public final class StatusBarController: NSObject {
    private let statusItem: NSStatusItem
    private let preferences: AppPreferences
    private let permissions: PermissionManager
    private var cancellables = Set<AnyCancellable>()

    public var onOpenPreferences: (() -> Void)?
    public var onShowSwitcherPreview: (() -> Void)?
    public var onRelaunch: (() -> Void)?
    public var onQuit: (() -> Void)?

    private let statusHeaderItem = NSMenuItem(title: "状态：初始化中", action: nil, keyEquivalent: "")
    private let toggleEnabledItem = NSMenuItem(title: "启用 Cmd + Tab 逐窗口切换", action: #selector(toggleEnabled), keyEquivalent: "")
    private let permissionWarningItem = NSMenuItem(title: "⚠️ 需要授予辅助功能权限…", action: #selector(openAccessibility), keyEquivalent: "")

    public init(preferences: AppPreferences, permissions: PermissionManager) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // Stable autosaveName ensures macOS and menu bar managers (e.g. Ice / Bartender)
        // remember the icon's pinned position across restarts.
        self.statusItem.autosaveName = "com.local.MacAltTab.statusItem"
        self.statusItem.isVisible = true
        self.preferences = preferences
        self.permissions = permissions
        super.init()

        configureMenu()
        bindState()
        updateUI()
    }

    private func configureMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false

        statusHeaderItem.isEnabled = false
        menu.addItem(statusHeaderItem)

        permissionWarningItem.target = self
        menu.addItem(permissionWarningItem)

        menu.addItem(.separator())

        toggleEnabledItem.target = self
        menu.addItem(toggleEnabledItem)

        let previewItem = NSMenuItem(title: "立即显示窗口列表", action: #selector(showPreview), keyEquivalent: "")
        previewItem.target = self
        menu.addItem(previewItem)

        menu.addItem(.separator())

        let prefsItem = NSMenuItem(title: "打开设置…", action: #selector(openPreferences), keyEquivalent: ",")
        prefsItem.target = self
        menu.addItem(prefsItem)

        let relaunchItem = NSMenuItem(title: "重启 Mac AltTab", action: #selector(relaunchApp), keyEquivalent: "")
        relaunchItem.target = self
        menu.addItem(relaunchItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 Mac AltTab", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func bindState() {
        preferences.$isEnabled
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateUI() }
            .store(in: &cancellables)

        preferences.$triggerModifier
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateUI() }
            .store(in: &cancellables)

        permissions.$hasAccessibility
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateUI() }
            .store(in: &cancellables)
    }

    private func updateUI() {
        let symbolName: String
        if !permissions.hasAccessibility {
            symbolName = "exclamationmark.triangle"
        } else if preferences.isEnabled {
            symbolName = "square.on.square"
        } else {
            symbolName = "pause.rectangle"
        }

        if let button = statusItem.button {
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Mac AltTab")?
                .withSymbolConfiguration(config)
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Mac AltTab \(AppVersion.display) (\(preferences.triggerModifier.displayName))"
        }

        permissionWarningItem.isHidden = permissions.hasAccessibility

        if !permissions.hasAccessibility {
            statusHeaderItem.title = "状态：等待辅助功能权限"
        } else if preferences.isEnabled {
            statusHeaderItem.title = "运行中：\(preferences.triggerModifier.displayName)"
        } else {
            statusHeaderItem.title = "已暂停"
        }

        toggleEnabledItem.title = "启用 \(preferences.triggerModifier.displayName)"
        toggleEnabledItem.state = preferences.isEnabled ? .on : .off
    }

    @objc private func toggleEnabled() {
        preferences.isEnabled.toggle()
    }

    @objc private func openAccessibility() {
        permissions.promptAccessibility()
        permissions.openAccessibilitySettings()
    }

    @objc private func showPreview() {
        onShowSwitcherPreview?()
    }

    @objc private func openPreferences() {
        onOpenPreferences?()
    }

    @objc private func relaunchApp() {
        onRelaunch?()
    }

    @objc private func quitApp() {
        onQuit?()
    }
}
