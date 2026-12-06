import AppKit
import SwiftUI

/// Borderless, non-activating floating HUD panel that appears over fullscreen apps and all Spaces.
@MainActor
public final class SwitcherPanelController {
    private let panel: NSPanel
    private let hostingView: NSHostingView<SwitcherView>
    public let viewModel: SwitcherViewModel

    private var outsideClickMonitor: Any?
    public var onOutsideClick: (() -> Void)?

    public var isVisible: Bool {
        panel.isVisible
    }

    public init(viewModel: SwitcherViewModel) {
        self.viewModel = viewModel
        self.hostingView = NSHostingView(rootView: SwitcherView(viewModel: viewModel))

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
        panel.hasShadow = false // Shadow drawn cleanly by SwiftUI card
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false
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
        let maxUsableWidth = screen.visibleFrame.width * 0.86 - 40
        let slotWidth = cardSize.cardWidth + 12
        let maxCols = max(1, min(6, Int(floor(maxUsableWidth / slotWidth))))
        return max(1, min(maxCols, max(1, itemCount)))
    }

    public func show(on target: SwitcherScreenTarget) {
        let screen = targetScreen(for: target)
        hostingView.layoutSubtreeIfNeeded()
        let fittingSize = hostingView.fittingSize

        let visible = screen.visibleFrame
        let clampedWidth = min(fittingSize.width, visible.width * 0.92)
        let clampedHeight = min(fittingSize.height, visible.height * 0.86)

        let originX = visible.midX - clampedWidth / 2
        let originY = visible.midY - clampedHeight / 2

        panel.setFrame(
            NSRect(x: originX, y: originY, width: clampedWidth, height: clampedHeight),
            display: true
        )
        panel.orderFrontRegardless()
        installOutsideClickMonitor()
    }

    public func resizeIfVisible(on target: SwitcherScreenTarget) {
        guard panel.isVisible else { return }
        show(on: target)
    }

    public func hide() {
        removeOutsideClickMonitor()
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

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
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
    }

    private func removeOutsideClickMonitor() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
    }
}
