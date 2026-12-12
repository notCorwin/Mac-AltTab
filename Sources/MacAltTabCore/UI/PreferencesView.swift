import AppKit
import ServiceManagement
import SwiftUI

@MainActor
public final class PreferencesWindowController: NSObject, NSWindowDelegate {
    private(set) lazy var window = makeWindow()
    private let preferences: AppPreferences
    private let permissions: PermissionManager
    public var onRelaunch: (() -> Void)?
    public var onQuit: (() -> Void)?

    public init(preferences: AppPreferences, permissions: PermissionManager) {
        self.preferences = preferences
        self.permissions = permissions
        super.init()
    }

    public func show() {
        // Temporarily switch from .accessory to .regular while the Settings window is open
        // so macOS Stage Manager (台前调度) recognizes and manages the window normally.
        let switchedToRegular = NSApp.activationPolicy() != .regular
        if switchedToRegular {
            NSApp.setActivationPolicy(.regular)
        }

        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if switchedToRegular {
            DispatchQueue.main.async { [window] in
                window.makeKeyAndOrderFront(nil)
                NSRunningApplication.current.activate(options: [.activateAllWindows])
            }
        }
    }

    private func makeWindow() -> NSWindow {
        let content = PreferencesView(
            preferences: preferences,
            permissions: permissions,
            onHide: { [weak self] in self?.window.performClose(nil) },
            onRelaunch: { [weak self] in self?.onRelaunch?() },
            onQuit: { [weak self] in self?.onQuit?() }
        )
        let hosting = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        window.title = "Mac AltTab 设置"
        window.titlebarSeparatorStyle = .none
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .windowBackgroundColor
        window.isMovableByWindowBackground = true
        window.collectionBehavior = [.primary, .managed, .participatesInCycle]
        window.isReleasedWhenClosed = false
        window.delegate = self

        // Size before centering. The hosting controller tracks subsequent changes in content height.
        window.setContentSize(hosting.view.fittingSize)
        updateHeightLimit(for: window)
        window.center()
        return window
    }

    public func windowDidChangeScreen(_ notification: Notification) {
        if let window = notification.object as? NSWindow {
            updateHeightLimit(for: window)
        }
    }

    private func updateHeightLimit(for window: NSWindow) {
        guard let screen = window.screen ?? NSScreen.main,
              let hosting = window.contentViewController as? NSHostingController<PreferencesView> else { return }
        let titlebarHeight = window.frame.height - window.contentLayoutRect.height
        hosting.rootView.maxContentHeight = screen.visibleFrame.height - titlebarHeight
    }

    public func windowWillClose(_ notification: Notification) {
        // Restore quiet background-only mode once the Settings window is closed.
        if NSApp.activationPolicy() != .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

public struct PreferencesView: View {
    @ObservedObject var preferences: AppPreferences
    @ObservedObject var permissions: PermissionManager
    private let onHide: (() -> Void)?
    private let onRelaunch: (() -> Void)?
    private let onQuit: (() -> Void)?
    var maxContentHeight: CGFloat?
    @State private var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled
    @State private var loginItemError: String?

    public init(
        preferences: AppPreferences,
        permissions: PermissionManager,
        onHide: (() -> Void)? = nil,
        onRelaunch: (() -> Void)? = nil,
        onQuit: (() -> Void)? = nil
    ) {
        self.preferences = preferences
        self.permissions = permissions
        self.onHide = onHide
        self.onRelaunch = onRelaunch
        self.onQuit = onQuit
    }

    public var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .vertical) {
                settingsCards
                ScrollView { settingsCards }.clipped()
            }
            Divider()
            footer
        }
        .frame(width: 540)
        .frame(maxHeight: maxContentHeight)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            permissions.refreshStatus()
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    private var settingsCards: some View {
        VStack(spacing: 14) {
            if !permissions.hasAccessibility {
                accessibilityNotice
            }
            windowScopeCard
            appearanceCard
            systemCard
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 16)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var accessibilityNotice: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text("需要辅助功能权限才能用 ⌘Tab 切换窗口。")
                .font(.callout)
            Spacer()
            Button("前往授权") {
                permissions.promptAccessibility()
                permissions.openAccessibilitySettings()
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.orange.opacity(0.28), lineWidth: 1)
        }
    }

    private var windowScopeCard: some View {
        let controlWidth: CGFloat = 280
        return settingsCard {
            settingsRow("普通窗口") {
                Picker("普通窗口", selection: $preferences.includeAllSpaces) {
                    Text("当前桌面").tag(false)
                    Text("所有桌面").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: controlWidth)
            }
            rowDivider
            settingsRow("额外包含") {
                HStack(spacing: 0) {
                    Toggle("最小化的窗口", isOn: $preferences.includeMinimized)
                    Spacer(minLength: 12)
                    Toggle("隐藏的窗口", isOn: $preferences.includeHidden)
                    Spacer(minLength: 12)
                    Toggle("全屏窗口", isOn: $preferences.includeFullscreen)
                }
                .toggleStyle(.checkbox)
                .frame(width: controlWidth)
            }
        }
    }

    private var appearanceCard: some View {
        settingsCard {
            toggleRow("显示窗口实时缩略图", isOn: $preferences.showThumbnails)
            if !permissions.hasScreenRecording {
                rowDivider
                HStack(spacing: 10) {
                    Image(systemName: "rectangle.dashed.badge.record")
                    Text("如需显示缩略图，请允许录屏并重启应用。\n未授权时仅显示应用图标和窗口标题。")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("打开设置") { permissions.openScreenRecordingSettings() }
                        .buttonStyle(.bordered)
                        .fixedSize()
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            rowDivider
            settingsRow("卡片尺寸") {
                Picker("卡片尺寸", selection: $preferences.cardSize) {
                    ForEach(CardSizePreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 190)
            }
            rowDivider
            settingsRow("面板显示位置") {
                Picker("面板显示位置", selection: $preferences.screenTarget) {
                    ForEach(SwitcherScreenTarget.allCases) { target in
                        Text(target.displayName).tag(target)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 190)
            }
        }
    }

    private var systemCard: some View {
        settingsCard {
            toggleRow("登录 macOS 时自动在后台启动", isOn: Binding(
                get: { launchAtLogin },
                set: { setLaunchAtLogin($0) }
            ))
            if let loginItemError {
                rowDivider
                Text(loginItemError)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            }
            rowDivider
            settingsRow("当前版本") {
                Text(AppVersion.display)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button("退出应用", role: .destructive) { onQuit?() }
            Button("重启应用") { onRelaunch?() }
            Spacer()
            if let onHide {
                Button("转入后台运行", action: onHide)
                    .buttonStyle(.borderedProminent)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        loginItemError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = SMAppService.mainApp.status == .enabled
        } catch {
            loginItemError = "设置开机自启失败（请以打包后的 .app 运行）：\(error.localizedDescription)"
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}

private extension PreferencesView {
    var rowDivider: some View { Divider().padding(.leading, 14) }

    func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return VStack(spacing: 0, content: content)
            .background(Color(nsColor: .controlBackgroundColor), in: shape)
            .overlay(shape.strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1))
    }

    func settingsRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 12) {
            Text(title)
            Spacer(minLength: 8)
            control()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}
