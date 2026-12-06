import CoreGraphics
import Foundation

/// Tracks Most-Recently-Used (MRU) window ordering at individual window granularity.
public final class MRUTracker: @unchecked Sendable {
    private let lock = NSLock()
    /// Ordered from most recently focused (index 0) to least recently focused.
    private var orderedIDs: [CGWindowID] = []

    public init(initialOrder: [CGWindowID] = []) {
        self.orderedIDs = initialOrder
    }

    /// Record that a window became focused/active, promoting it to the front of MRU order.
    public func recordFocus(windowID: CGWindowID) {
        guard windowID != kCGNullWindowID else { return }
        lock.lock()
        defer { lock.unlock() }

        if orderedIDs.first == windowID {
            return
        }
        orderedIDs.removeAll { $0 == windowID }
        orderedIDs.insert(windowID, at: 0)
    }

    /// Remove a destroyed/closed window from tracking.
    public func remove(windowID: CGWindowID) {
        lock.lock()
        defer { lock.unlock() }
        orderedIDs.removeAll { $0 == windowID }
    }

    /// Remove all windows owned by a terminated process (pass their known IDs).
    public func prune(keeping liveWindowIDs: Set<CGWindowID>) {
        lock.lock()
        defer { lock.unlock() }
        orderedIDs.removeAll { !liveWindowIDs.contains($0) }
    }

    /// Current raw MRU snapshot.
    public var snapshot: [CGWindowID] {
        lock.lock()
        defer { lock.unlock() }
        return orderedIDs
    }

    /// Sorts live windows by MRU order.
    /// Windows not yet recorded in MRU preserve their relative fallback order (typically WindowServer z-order)
    /// and are appended to the tracker so future cycles stay stable.
    public func sort(
        windows: [WindowInfo],
        minimizedAtEnd: Bool = true,
        activeWindowID: CGWindowID? = nil
    ) -> [WindowInfo] {
        lock.lock()
        defer { lock.unlock() }

        if let activeID = activeWindowID, activeID != kCGNullWindowID,
           windows.contains(where: { $0.id == activeID }) {
            orderedIDs.removeAll { $0 == activeID }
            orderedIDs.insert(activeID, at: 0)
        }

        let liveSet = Set(windows.map(\.id))
        orderedIDs.removeAll { !liveSet.contains($0) }

        let trackedSet = Set(orderedIDs)
        for window in windows where !trackedSet.contains(window.id) {
            orderedIDs.append(window.id)
        }

        var rankByID: [CGWindowID: Int] = [:]
        rankByID.reserveCapacity(orderedIDs.count)
        for (index, id) in orderedIDs.enumerated() {
            rankByID[id] = index
        }

        return windows.sorted { lhs, rhs in
            if minimizedAtEnd {
                let lhsDeprioritized = lhs.isMinimized || lhs.isHidden
                let rhsDeprioritized = rhs.isMinimized || rhs.isHidden
                if lhsDeprioritized != rhsDeprioritized {
                    return !lhsDeprioritized
                }
            }
            let lhsRank = rankByID[lhs.id] ?? Int.max
            let rhsRank = rankByID[rhs.id] ?? Int.max
            return lhsRank < rhsRank
        }
    }
}
