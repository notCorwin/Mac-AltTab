import AppKit
import SwiftUI

/// Borderless, non-activating floating HUD panel that appears over fullscreen apps and all Spaces.
@MainActor
public final class SwitcherPanelController {
    private let panel: NSPanel
    private let hostingView: NSHostingView<SwitcherView>
    public let viewModel: SwitcherViewModel

    private var outsideClickMonitor: Any?
    private var globalMouseMoveMonitor: Any?
    private var localMouseMoveMonitor: Any?
    private var pointerHoverGate = PointerHoverGate()
    private var lastShadowSize: CGSize = .zero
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

    public func show(on target: SwitcherScreenTarget) {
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
        if lastShadowSize != frame.size {
            panel.invalidateShadow()
            lastShadowSize = frame.size
        }
        panel.orderFrontRegardless()
        installEventMonitors()
    }

    public func suppressPointerHover() {
        pointerHoverGate.suppress(at: NSEvent.mouseLocation)
        if viewModel.isPointerHoverActive {
            viewModel.isPointerHoverActive = false
        }
    }

    public func resizeIfVisible(on target: SwitcherScreenTarget) {
        guard panel.isVisible else { return }
        show(on: target)
    }

    public func hide() {
        removeEventMonitors()
        pointerHoverGate.reset()
        viewModel.clearHoverState()
        panel.orderOut(nil)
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
