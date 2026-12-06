import AppKit
import ServiceManagement
import SwiftUI

@MainActor
public final class PreferencesWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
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

        let targetWindow: NSWindow
        if let existing = window {
            targetWindow = existing
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
        } else {
            let contentView = PreferencesView(
                preferences: preferences,
                permissions: permissions,
                onRelaunch: { [weak self] in self?.onRelaunch?() },
                onQuit: { [weak self] in self?.onQuit?() }
            )
            let hosting = NSHostingController(rootView: contentView)

            let newWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 520, height: 580),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            newWindow.title = "Mac AltTab 设置"
            newWindow.minSize = NSSize(width: 480, height: 520)
            newWindow.level = .normal
            newWindow.collectionBehavior = [.primary, .managed, .participatesInCycle]
            newWindow.delegate = self
            newWindow.contentViewController = hosting
            newWindow.center()
            newWindow.isReleasedWhenClosed = false
            self.window = newWindow
            targetWindow = newWindow
        }

        targetWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if switchedToRegular {
            DispatchQueue.main.async {
                targetWindow.makeKeyAndOrderFront(nil)
                NSRunningApplication.current.activate(options: [.activateAllWindows])
            }
        }
    }

    public func windowWillClose(_ notification: Notification) {
        // Restore quiet menu-bar-only mode once the Settings window is closed.
        if NSApp.activationPolicy() != .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

public struct PreferencesView: View {
    @ObservedObject var preferences: AppPreferences
    @ObservedObject var permissions: PermissionManager
    var onRelaunch: (() -> Void)?
    var onQuit: (() -> Void)?
    @State private var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled
    @State private var loginItemError: String?

    public init(
        preferences: AppPreferences,
        permissions: PermissionManager,
        onRelaunch: (() -> Void)? = nil,
        onQuit: (() -> Void)? = nil
    ) {
        self.preferences = preferences
        self.permissions = permissions
        self.onRelaunch = onRelaunch
        self.onQuit = onQuit
    }

    public var body: some View {
        Form {
            permissionsSection
            shortcutSection
            windowBehaviorSection
            appearanceSection
            systemSection
        }
        .formStyle(.grouped)
        .frame(minWidth: 480, minHeight: 520)
        .onAppear {
            permissions.refreshStatus()
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    private var permissionsSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: permissions.hasAccessibility ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(permissions.hasAccessibility ? .green : .orange)

                VStack(alignment: .leading, spacing: 2) {
                    Text("辅助功能权限（必需）")
                        .font(.headline)
                    Text(permissions.hasAccessibility
                         ? "已授权，可以拦截 Cmd + Tab 并逐窗口切换。"
                         : "需要授予辅助功能权限才能拦截系统 Cmd + Tab 并枚举/切换窗口。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if !permissions.hasAccessibility {
                    Button("前往授权") {
                        permissions.promptAccessibility()
                        permissions.openAccessibilitySettings()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(.vertical, 2)

            HStack(spacing: 12) {
                Image(systemName: permissions.hasScreenRecording ? "checkmark.circle.fill" : "rectangle.dashed.badge.record")
                    .font(.system(size: 20))
                    .foregroundStyle(permissions.hasScreenRecording ? .green : .secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text("录屏权限（可选，用于窗口缩略图）")
                        .font(.headline)
                    Text(permissions.hasScreenRecording
                         ? "已授权，切换面板将显示实时窗口缩略图预览。"
                         : "未授权时将使用应用图标与标题卡片；在系统设置授权后需重新打开本应用生效。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if !permissions.hasScreenRecording {
                    Button("打开设置") {
                        permissions.openScreenRecordingSettings()
                    }
                }
            }
            .padding(.vertical, 2)
        } header: {
            Text("系统权限")
        }
    }

    private var shortcutSection: some View {
        Section {
            Toggle("启用逐窗口切换拦截", isOn: $preferences.isEnabled)

            Picker("切换快捷键", selection: $preferences.triggerModifier) {
                ForEach(TriggerModifier.allCases) { mod in
                    Text(mod.displayName).tag(mod)
                }
            }

            HStack {
                Text("面板弹出延迟")
                Spacer()
                Slider(
                    value: Binding(
                        get: { Double(preferences.showDelayMs) },
                        set: { preferences.showDelayMs = Int($0.rounded()) }
                    ),
                    in: 0...200,
                    step: 10
                )
                .frame(width: 150)
                Text("\(preferences.showDelayMs) ms")
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 56, alignment: .trailing)
            }
        } header: {
            Text("快捷键与响应")
        } footer: {
            Text("快速轻按 \(preferences.triggerModifier.symbol)+Tab 立即在最近两个窗口间来回切换；按住 \(preferences.triggerModifier.symbol) 键可展开面板并用 Tab / 方向键遍历所有窗口。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var windowBehaviorSection: some View {
        Section {
            Toggle("包含所有桌面空间（Spaces）与全屏窗口", isOn: $preferences.includeAllSpaces)
            Toggle("包含已最小化的窗口", isOn: $preferences.includeMinimized)
            if preferences.includeMinimized {
                Toggle("将已最小化 / 隐藏的窗口排在列表末尾", isOn: $preferences.minimizedAtEnd)
            }
        } header: {
            Text("窗口列表范围")
        }
    }

    private var appearanceSection: some View {
        Section {
            Toggle("显示窗口实时缩略图", isOn: $preferences.showThumbnails)

            Picker("卡片尺寸", selection: $preferences.cardSize) {
                ForEach(CardSizePreset.allCases) { preset in
                    Text(preset.displayName).tag(preset)
                }
            }

            Picker("面板显示位置", selection: $preferences.screenTarget) {
                ForEach(SwitcherScreenTarget.allCases) { target in
                    Text(target.displayName).tag(target)
                }
            }
        } header: {
            Text("外观与显示")
        }
    }

    private var systemSection: some View {
        Section {
            Toggle("登录时自动启动", isOn: Binding(
                get: { launchAtLogin },
                set: { newValue in
                    setLaunchAtLogin(newValue)
                }
            ))

            if let loginItemError {
                Text(loginItemError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Text("应用控制")
                Spacer()
                Button("重启应用") {
                    onRelaunch?()
                }
                Button("退出 Mac AltTab", role: .destructive) {
                    onQuit?()
                }
            }
        } header: {
            Text("系统集成")
        } footer: {
            Text("Mac AltTab 常驻于顶部菜单栏（若使用 Ice / Bartender 等菜单栏管理工具，可在隐藏区找到图标并拖拽到常驻区）。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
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
