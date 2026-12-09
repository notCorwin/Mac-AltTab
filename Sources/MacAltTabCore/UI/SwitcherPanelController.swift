import AppKit
import QuartzCore
import SwiftUI

/// Borderless, non-activating floating HUD panel that appears over fullscreen apps and all Spaces.
@MainActor
public final class SwitcherPanelController {
    private let panel: NSPanel
    private let hostingView: NSHostingView<SwitcherView>
    public let viewModel: SwitcherViewModel

    private var outsideClickMonitor: Any?
    private var localOutsideClickMonitor: Any?
    private var globalMouseMoveMonitor: Any?
    private var localMouseMoveMonitor: Any?
    private var pointerHoverGate = PointerHoverGate()
    private var lastShadowSize: CGSize = .zero
    private var isWarmedUp = false
    private var pendingMonitorInstall = false
    public var onOutsideClick: (() -> Void)?

    public var isVisible: Bool {
        panel.isVisible
    }

    public init(viewModel: SwitcherViewModel) {
        self.viewModel = viewModel
        self.hostingView = NSHostingView(rootView: SwitcherView(viewModel: viewModel))
        // Disable automatic AppKit window resizing from NSHostingView intrinsicContentSize,
        // which otherwise expands the panel down-right from its top-left corner after SwiftUI updates.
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

    /// Computes optimal grid column count based on target screen width and card size.
    public func computeColumns(
        itemCount: Int,
        screenTarget: SwitcherScreenTarget,
        cardSize: CardSizePreset
    ) -> Int {
        let screen = targetScreen(for: screenTarget)
        return SwitcherLayout.computeColumns(
            itemCount: itemCount,
            visibleFrame: screen.visibleFrame,
            cardSize: cardSize
        )
    }

    /// Eagerly constructs the multi-card SwiftUI WindowCardView + VisualEffectBackground view graph
    /// and materializes the NSPanel WindowServer backing store offscreen at startup so the very first
    /// Cmd+Tab never pays the ~30-90ms cold SwiftUI + WindowServer backdrop initialization penalty.
    public func warmUp() {
        guard !isWarmedUp, !panel.isVisible else { return }
        isWarmedUp = true

        let dummyIcon = NSWorkspace.shared.icon(for: .application)
        let dummyThumb: NSImage? = {
            guard let ctx = CGContext(
                data: nil,
                width: 16,
                height: 10,
                bitsPerComponent: 8,
                bytesPerRow: 16 * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ), let cg = ctx.makeImage() else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: 16, height: 10))
        }()

        // Warm a realistic 2x3 multi-card grid with full footer hints so LazyVStack, HStack,
        // WindowCardView (selected + unselected), and shortcut badges are all initialized.
        // Keep the warmed view graph mounted (never reset items to []) so SwiftUI does not tear down
        // windowGrid + ScrollView + footerBar and pay a ~25-35ms rebuild cost on the first real Cmd+Tab.
        let dummyItems: [SwitcherWindowItem] = (1...6).map { idx in
            let info = WindowInfo(
                id: CGWindowID(UInt32.max - UInt32(idx)),
                pid: -1,
                appName: "Warmup",
                bundleIdentifier: nil,
                title: "Warmup \(idx)",
                frame: CGRect(x: 0, y: 0, width: 640, height: 400),
                isMinimized: false,
                isHidden: false,
                isOnActiveSpace: true,
                isFullscreen: false
            )
            return SwitcherWindowItem(info: info, appIcon: dummyIcon, thumbnail: dummyThumb)
        }

        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let warmSize = SwitcherLayout.panelSize(
            itemCount: dummyItems.count,
            columns: 3,
            cardSize: viewModel.cardSize,
            showThumbnails: true,
            visibleFrame: visible
        )
        let warmFrame = SwitcherLayout.centeredFrame(size: warmSize, in: visible)

        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        viewModel.applySession(
            items: dummyItems,
            selectedIndex: 1,
            columns: 3,
            cardSize: viewModel.cardSize,
            showThumbnails: true,
            triggerSymbol: viewModel.triggerSymbol
        )
        panel.setFrame(warmFrame, display: false)
        hostingView.frame = NSRect(origin: .zero, size: warmFrame.size)
        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()
        panel.orderFrontRegardless()
        panel.invalidateShadow()
        lastShadowSize = warmFrame.size
        CATransaction.flush()
        panel.orderOut(nil)
        panel.ignoresMouseEvents = false
        panel.alphaValue = 1
    }

    /// Pre-stages the real discovered window grid into the hidden panel off the hotkey critical path
    /// (e.g., right after startup discovery completes) so the very first Cmd+Tab matches the exact
    /// column count, card count, and window shadow size with zero cold layout/shadow penalty.
    public func prestageLayout(
        items: [SwitcherWindowItem],
        columns: Int,
        cardSize: CardSizePreset,
        showThumbnails: Bool,
        triggerSymbol: String,
        screenTarget: SwitcherScreenTarget
    ) {
        guard !panel.isVisible, !items.isEmpty else { return }
        let screen = targetScreen(for: screenTarget)
        let visible = screen.visibleFrame
        let size = SwitcherLayout.panelSize(
            itemCount: items.count,
            columns: columns,
            cardSize: cardSize,
            showThumbnails: showThumbnails,
            visibleFrame: visible
        )
        let frame = SwitcherLayout.centeredFrame(size: size, in: visible)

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
        let screen = targetScreen(for: target)
        let visible = screen.visibleFrame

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
        if needsShadowInvalidation {
            lastShadowSize = frame.size
        }
        panel.orderFrontRegardless()

        // Defer window shadow recomputation and global NSEvent monitor registration (~0.5-3ms)
        // to the next RunLoop turn so the first frame commits to WindowServer immediately.
        if needsShadowInvalidation {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.panel.isVisible else { return }
                self.panel.invalidateShadow()
            }
        }
        if reinstallMonitors && outsideClickMonitor == nil && !pendingMonitorInstall {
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
            if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) {
                return screen
            }
            return NSScreen.main ?? NSScreen.screens.first ?? NSScreen()
        case .activeWindowScreen:
            return NSScreen.main ?? NSScreen.screens.first ?? NSScreen()
        }
    }

    private func installEventMonitors() {
        removeEventMonitors()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.panel.isVisible else { return }
                let clickLoc = NSEvent.mouseLocation
                if !self.panel.frame.contains(clickLoc) {
                    self.onOutsideClick?()
                }
            }
        }

        localOutsideClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.panel.isVisible else { return }
                if event.window !== self.panel && !self.panel.frame.contains(NSEvent.mouseLocation) {
                    self.onOutsideClick?()
                }
            }
            return event
        }

        globalMouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMouseMoved()
            }
        }

        localMouseMoveMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved]
        ) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleMouseMoved()
            }
            return event
        }
    }

    private func handleMouseMoved() {
        guard panel.isVisible else { return }
        if pointerHoverGate.recordPointerMove(to: NSEvent.mouseLocation),
           !viewModel.isPointerHoverActive {
            viewModel.isPointerHoverActive = true
        }
    }

    private func removeEventMonitors() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
        if let monitor = localOutsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            localOutsideClickMonitor = nil
        }
        if let monitor = globalMouseMoveMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMoveMonitor = nil
        }
        if let monitor = localMouseMoveMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMoveMonitor = nil
        }
    }
}
