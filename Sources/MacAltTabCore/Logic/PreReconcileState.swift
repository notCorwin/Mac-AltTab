import Foundation

/// Stale-while-revalidate metadata cache for off-main-thread window pre-reconciliation.
/// Guarantees Cmd+Tab never blocks the main thread on synchronous `CGWindowListCopyWindowInfo`
/// during window-change bursts while keeping MRU ordering and active-window identity accurate.
internal struct PreReconcileState {
    enum Resolution {
        /// Snapshot is fresh and post-dates the latest focus and window-list changes.
        case fresh(DiscoveredWindows)
        /// Snapshot can be rendered immediately (<0.1ms) while an async `fastReconcileAsync`
        /// reconciles any in-flight window additions/closures off the main thread.
        case staleWhileRevalidate(snapshot: DiscoveredWindows, trustActiveWindowID: Bool)
        /// No cached snapshot exists yet (very early startup before initial discovery completes).
        case syncRequired
    }

    private(set) var snapshot: DiscoveredWindows?
    private(set) var capturedAtNs: UInt64 = 0
    private(set) var isDirty: Bool = false
    private(set) var lastFocusChangeNs: UInt64 = 0

    mutating func store(_ snapshot: DiscoveredWindows, capturedAtNs: UInt64, clearDirty: Bool = true) {
        self.snapshot = snapshot
        self.capturedAtNs = capturedAtNs
        if clearDirty {
            self.isDirty = false
        }
    }

    /// Marks the current snapshot as dirty without discarding it (stale-while-revalidate).
    mutating func markDirty() {
        isDirty = true
    }

    /// Records a focus transition so an older snapshot never overwrites `MRUTracker`'s fresh head.
    mutating func recordFocusChange(atNs nowNs: UInt64) {
        if nowNs > lastFocusChangeNs {
            lastFocusChangeNs = nowNs
        }
    }

    func shouldTriggerAsyncRefresh(nowNs: UInt64, minIntervalMs: Double) -> Bool {
        guard snapshot != nil, capturedAtNs > 0 else { return true }
        if isDirty || capturedAtNs < lastFocusChangeNs {
            return true
        }
        guard nowNs >= capturedAtNs else { return false }
        return Double(nowNs - capturedAtNs) / 1_000_000.0 >= minIntervalMs
    }

    func resolveForSession(
        nowNs: UInt64,
        fallbackCached: DiscoveredWindows?,
        freshMaxAgeMs: Double = 400,
        staleWhileRevalidateMaxAgeMs: Double = 3_000
    ) -> Resolution {
        if let snap = snapshot, capturedAtNs > 0 {
            let ageMs = nowNs >= capturedAtNs ? Double(nowNs - capturedAtNs) / 1_000_000.0 : 0
            let postDatesFocus = capturedAtNs >= lastFocusChangeNs
            if !isDirty && postDatesFocus && ageMs <= freshMaxAgeMs {
                return .fresh(snap)
            }
            if ageMs <= staleWhileRevalidateMaxAgeMs {
                return .staleWhileRevalidate(
                    snapshot: snap,
                    trustActiveWindowID: postDatesFocus && !isDirty
                )
            }
        }
        if let fallback = snapshot ?? fallbackCached {
            return .staleWhileRevalidate(snapshot: fallback, trustActiveWindowID: false)
        }
        return .syncRequired
    }
}
