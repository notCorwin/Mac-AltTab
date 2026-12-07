import CoreGraphics
import Foundation

public enum SwitchDirection: Sendable {
    case forward
    case backward
}

public enum NavigationDirection: Sendable {
    case left
    case right
    case up
    case down
}

/// Pure, deterministic state machine for an active Alt+Tab switching session.
public struct SwitcherSession: Sendable {
    public private(set) var isActive: Bool = false
    public private(set) var windows: [WindowInfo] = []
    public private(set) var selectedIndex: Int = 0

    public init() {}

    public var selectedWindow: WindowInfo? {
        guard isActive, windows.indices.contains(selectedIndex) else { return nil }
        return windows[selectedIndex]
    }

    /// Starts a new switcher session with MRU-ordered windows.
    /// Mimics Windows Alt+Tab:
    /// - Forward (`Cmd + Tab`): selects index 1 (previous MRU window) if >= 2 windows exist, else 0.
    /// - Backward (`Cmd + Shift + Tab`): selects the last window if >= 2 windows exist, else 0.
    @discardableResult
    public mutating func begin(windows: [WindowInfo], direction: SwitchDirection) -> WindowInfo? {
        guard !windows.isEmpty else {
            reset()
            return nil
        }

        self.windows = windows
        self.isActive = true

        if windows.count == 1 {
            self.selectedIndex = 0
        } else {
            switch direction {
            case .forward:
                self.selectedIndex = 1
            case .backward:
                self.selectedIndex = windows.count - 1
            }
        }
        return selectedWindow
    }

    /// Advances selection by one slot in the given cycle direction with wrap-around.
    @discardableResult
    public mutating func cycle(_ direction: SwitchDirection) -> WindowInfo? {
        guard isActive, !windows.isEmpty else { return nil }
        let count = windows.count
        switch direction {
        case .forward:
            selectedIndex = (selectedIndex + 1) % count
        case .backward:
            selectedIndex = (selectedIndex - 1 + count) % count
        }
        return selectedWindow
    }

    /// Navigates selection across a 2D grid with the given number of columns.
    @discardableResult
    public mutating func navigate(_ direction: NavigationDirection, columns: Int) -> WindowInfo? {
        guard isActive, !windows.isEmpty else { return nil }
        let cols = max(1, columns)
        let count = windows.count

        switch direction {
        case .left:
            selectedIndex = (selectedIndex - 1 + count) % count
        case .right:
            selectedIndex = (selectedIndex + 1) % count
        case .up:
            if selectedIndex - cols >= 0 {
                selectedIndex -= cols
            } else {
                // Wrap to bottom-most row in same column (or last element if partial row)
                let col = selectedIndex % cols
                let lastRowStart = ((count - 1) / cols) * cols
                let target = lastRowStart + col
                selectedIndex = target < count ? target : max(0, target - cols)
            }
        case .down:
            if selectedIndex + cols < count {
                selectedIndex += cols
            } else {
                // Wrap to top row in same column
                selectedIndex = selectedIndex % cols
            }
        }
        return selectedWindow
    }

    /// Directly selects an index (e.g., via mouse click).
    @discardableResult
    public mutating func select(index: Int) -> WindowInfo? {
        guard isActive, windows.indices.contains(index) else { return nil }
        selectedIndex = index
        return selectedWindow
    }

    /// Removes a window from the active session (e.g., after Cmd+W close).
    public mutating func removeWindow(id: CGWindowID) {
        guard isActive, let removedIdx = windows.firstIndex(where: { $0.id == id }) else { return }
        windows.remove(at: removedIdx)
        if windows.isEmpty {
            reset()
        } else if selectedIndex >= windows.count {
            selectedIndex = windows.count - 1
        } else if removedIdx < selectedIndex {
            selectedIndex = max(0, selectedIndex - 1)
        }
    }

    /// Reconciles the active session with a refreshed window list while preserving the
    /// currently selected window whenever it still exists.
    public mutating func reconcile(windows updatedWindows: [WindowInfo]) {
        guard isActive else { return }
        guard !updatedWindows.isEmpty else {
            reset()
            return
        }

        let previousSelectedID = selectedWindow?.id
        self.windows = updatedWindows

        if let previousSelectedID,
           let matchingIdx = updatedWindows.firstIndex(where: { $0.id == previousSelectedID }) {
            selectedIndex = matchingIdx
        } else {
            selectedIndex = min(selectedIndex, updatedWindows.count - 1)
        }
    }

    /// Commits the session and returns the window to focus, then resets.
    public mutating func commit() -> WindowInfo? {
        let chosen = selectedWindow
        reset()
        return chosen
    }

    /// Cancels the session without switching focus.
    public mutating func cancel() {
        reset()
    }

    private mutating func reset() {
        isActive = false
        windows = []
        selectedIndex = 0
    }
}

/// Controls whether pointer hover chrome (subtle highlight / close button) should be shown.
/// Opening the switcher or navigating via keyboard suppresses pointer hover until the cursor
/// intentionally moves past a small threshold. Mouse clicks are never gated by this state.
public struct PointerHoverGate: Sendable {
    public private(set) var isHoverActive: Bool = false
    private var anchorLocation: CGPoint?
    private let activationDistance: CGFloat

    public init(activationDistance: CGFloat = 2.0) {
        self.activationDistance = max(0, activationDistance)
    }

    /// Suppresses hover visuals from the current cursor location until genuine movement occurs.
    public mutating func suppress(at location: CGPoint) {
        isHoverActive = false
        anchorLocation = location
    }

    /// Resets hover gating completely (e.g., when hiding the switcher panel).
    public mutating func reset() {
        isHoverActive = false
        anchorLocation = nil
    }

    /// Records a mouse movement event and returns whether hover visuals are now active.
    @discardableResult
    public mutating func recordPointerMove(to location: CGPoint) -> Bool {
        if isHoverActive {
            return true
        }
        guard let anchor = anchorLocation else {
            anchorLocation = location
            return false
        }
        let dx = location.x - anchor.x
        let dy = location.y - anchor.y
        if (dx * dx + dy * dy) >= (activationDistance * activationDistance) {
            isHoverActive = true
        }
        return isHoverActive
    }
}
