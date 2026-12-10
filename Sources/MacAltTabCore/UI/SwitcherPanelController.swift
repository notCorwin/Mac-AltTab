import AppKit
import QuartzCore
import SwiftUI

/// Borderless, non-activating floating HUD panel that appears over fullscreen apps and all Spaces.
@MainActor
public final class SwitcherPanelController {
    private let panel: NSPanel
    private let hostingView: NSHostingView<SwitcherView>
    public let viewModel: SwitcherViewModel

    private var eventMonitors: [Any] = []
    private var pointerHoverGate = PointerHoverGate()
    private var lastShadowSize: CGSize = .zero
    private var isWarmedUp = false
    private var pendingMonitorInstall = false
    public var onOutsideClick: (() -> Void)?

    public var isVisible: Bool { panel.isVisible }

    public init(viewModel: SwitcherViewModel) {
        self.viewModel = viewModel
        self.hostingView = NSHostingView(rootView: SwitcherView(viewModel: viewModel))
        // Disable automatic AppKit window resizing from NSHostingView intrinsicContentSize.
        self.hostingView.sizingOptions = []

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 200),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow)))
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.canHide = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        panel.isMovable = false
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .canJoinAllApplications,
            .fullScreenAuxiliary,
            .transient,
            .ignoresCycle
        ]
        panel.contentView = hostingView
        self.panel = panel
    }

    public func computeColumns(
        itemCount: Int,
        screenTarget: SwitcherScreenTarget,
        cardSize: CardSizePreset
    ) -> Int {
        SwitcherLayout.computeColumns(
            itemCount: itemCount,
            visibleFrame: targetScreen(for: screenTarget).visibleFrame,
            cardSize: cardSize
        )
    }

    /// Eagerly constructs the multi-card SwiftUI view graph and materializes the NSPanel backing store
    /// offscreen at startup so the first Cmd+Tab never pays cold SwiftUI + backdrop initialization cost.
    public func warmUp() {
        guard !isWarmedUp, !panel.isVisible else { return }
        isWarmedUp = true

        let dummyIcon = NSWorkspace.shared.icon(for: .application)
        let dummyThumb: NSImage? = {
            let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            guard let ctx = CGContext(
                data: nil, width: 16, height: 10, bitsPerComponent: 8, bytesPerRow: 16 * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo
            ), let cg = ctx.makeImage() else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: 16, height: 10))
        }()

        let dummyItems: [SwitcherWindowItem] = (1...6).map { idx in
            let info = WindowInfo(
                id: CGWindowID(UInt32.max - UInt32(idx)),
                pid: -1,
                appName: "Warmup",
                title: "Warmup \(idx)",
                frame: CGRect(x: 0, y: 0, width: 640, height: 400)
            )
            return SwitcherWindowItem(info: info, appIcon: dummyIcon, thumbnail: dummyThumb)
        }

        stageOffscreen(
            items: dummyItems,
            columns: 3,
            cardSize: viewModel.cardSize,
            showThumbnails: true,
            triggerSymbol: viewModel.triggerSymbol,
            visibleFrame: (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
    }

    /// Pre-stages the real discovered window grid into the hidden panel off the hotkey critical path.
    public func prestageLayout(
        items: [SwitcherWindowItem],
        columns: Int,
        cardSize: CardSizePreset,
        showThumbnails: Bool,
        triggerSymbol: String,
        screenTarget: SwitcherScreenTarget
    ) {
        guard !panel.isVisible, !items.isEmpty else { return }
        stageOffscreen(
            items: items,
            columns: columns,
            cardSize: cardSize,
            showThumbnails: showThumbnails,
            triggerSymbol: triggerSymbol,
            visibleFrame: targetScreen(for: screenTarget).visibleFrame
        )
    }

    private func stageOffscreen(
        items: [SwitcherWindowItem],
        columns: Int,
        cardSize: CardSizePreset,
        showThumbnails: Bool,
        triggerSymbol: String,
        visibleFrame: CGRect
    ) {
        let size = SwitcherLayout.panelSize(
            itemCount: items.count, columns: columns, cardSize: cardSize,
            showThumbnails: showThumbnails, visibleFrame: visibleFrame
        )
        let frame = SwitcherLayout.centeredFrame(size: size, in: visibleFrame)

        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        viewModel.applySession(
            items: items,
            selectedIndex: min(1, max(0, items.count - 1)),
            columns: columns,
            cardSize: cardSize,
            showThumbnails: showThumbnails,
            triggerSymbol: triggerSymbol
        )
        panel.setFrame(frame, display: false)
        hostingView.frame = NSRect(origin: .zero, size: frame.size)
        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()
        panel.orderFrontRegardless()
        if lastShadowSize != frame.size {
            panel.invalidateShadow()
            lastShadowSize = frame.size
        }
        CATransaction.flush()
        panel.orderOut(nil)
        panel.ignoresMouseEvents = false
        panel.alphaValue = 1
    }

    public func show(on target: SwitcherScreenTarget) {
        layoutAndPresent(on: target, reinstallMonitors: true)
    }

    public func suppressPointerHover() {
        pointerHoverGate.suppress(at: NSEvent.mouseLocation)
        if viewModel.isPointerHoverActive {
            viewModel.isPointerHoverActive = false
        }
    }

    public func resizeIfVisible(on target: SwitcherScreenTarget) {
        guard panel.isVisible else { return }
        layoutAndPresent(on: target, reinstallMonitors: false)
    }

    public func hide() {
        pendingMonitorInstall = false
        removeEventMonitors()
        pointerHoverGate.reset()
        viewModel.clearHoverState()
        panel.orderOut(nil)
    }

    private func layoutAndPresent(on target: SwitcherScreenTarget, reinstallMonitors: Bool) {
        let visible = targetScreen(for: target).visibleFrame
        let size = SwitcherLayout.panelSize(
            itemCount: viewModel.items.count,
            columns: viewModel.columns,
            cardSize: viewModel.cardSize,
            showThumbnails: viewModel.showThumbnails,
            visibleFrame: visible
        )
        let frame = SwitcherLayout.centeredFrame(size: size, in: visible)

        suppressPointerHover()
        panel.setFrame(frame, display: false)
        hostingView.frame = NSRect(origin: .zero, size: frame.size)
        hostingView.layoutSubtreeIfNeeded()
        let needsShadowInvalidation = lastShadowSize != frame.size
        if needsShadowInvalidation { lastShadowSize = frame.size }
        panel.orderFrontRegardless()

        if needsShadowInvalidation {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.panel.isVisible else { return }
                self.panel.invalidateShadow()
            }
        }
        if reinstallMonitors && eventMonitors.isEmpty && !pendingMonitorInstall {
            pendingMonitorInstall = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingMonitorInstall else { return }
                self.pendingMonitorInstall = false
                guard self.panel.isVisible else { return }
                self.installEventMonitors()
            }
        }
    }

    private func targetScreen(for target: SwitcherScreenTarget) -> NSScreen {
        switch target {
        case .mainScreen:
            return NSScreen.screens.first ?? NSScreen.main ?? NSScreen()
        case .mouseScreen:
            let mouseLoc = NSEvent.mouseLocation
            return NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) })
                ?? NSScreen.main ?? NSScreen.screens.first ?? NSScreen()
        case .activeWindowScreen:
            return NSScreen.main ?? NSScreen.screens.first ?? NSScreen()
        }
    }

    private func installEventMonitors() {
        removeEventMonitors()
        let clickMask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]

        let monitors: [Any?] = [
            NSEvent.addGlobalMonitorForEvents(matching: clickMask) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.panel.isVisible, !self.panel.frame.contains(NSEvent.mouseLocation) else { return }
                    self.onOutsideClick?()
                }
            },
            NSEvent.addLocalMonitorForEvents(matching: clickMask) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, self.panel.isVisible,
                          event.window !== self.panel, !self.panel.frame.contains(NSEvent.mouseLocation) else { return }
                    self.onOutsideClick?()
                }
                return event
            },
            NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleMouseMoved() }
            },
            NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
                Task { @MainActor [weak self] in self?.handleMouseMoved() }
                return event
            }
        ]
        eventMonitors = monitors.compactMap { $0 }
    }

    private func handleMouseMoved() {
        guard panel.isVisible else { return }
        if pointerHoverGate.recordPointerMove(to: NSEvent.mouseLocation), !viewModel.isPointerHoverActive {
            viewModel.isPointerHoverActive = true
        }
    }

    private func removeEventMonitors() {
        for monitor in eventMonitors {
            NSEvent.removeMonitor(monitor)
        }
        eventMonitors.removeAll()
    }
}
