import CoreGraphics
import Foundation

/// Pure filtering rules to determine whether a macOS window belongs in the Alt+Tab switcher.
public enum WindowFilter {
    /// Minimum size for a standard user window (filters 1x1 sentinel windows, drag proxies, status helpers).
    public static let minimumDimension: CGFloat = 50

    /// System processes / bundle identifiers whose windows should never appear in Alt+Tab.
    public static let excludedBundleIdentifiers: Set<String> = [
        "com.apple.dock",
        "com.apple.WindowManager",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.Spotlight",
        "com.apple.SystemUIServer",
        "com.apple.loginwindow",
        "com.apple.ScreenSaver.Engine",
        "com.apple.CoreServicesUIAgent",
        "com.apple.OSDUIHelper",
        "com.apple.inputmethod.SCIM",
        "com.apple.inputmethod.TCIM",
        "com.apple.inputmethod.Kotoeri",
        "com.apple.EmojiFunctionRowIM_Extension"
    ]

    /// Standard AX subroles accepted for switchable windows.
    public static let acceptedAXSubroles: Set<String> = [
        "AXStandardWindow",
        "AXDialog"
    ]

    public struct Candidate: Sendable {
        public let windowID: CGWindowID
        public let pid: pid_t
        public let ownerBundleID: String?
        public let isRegularApp: Bool
        public let layer: Int
        public let alpha: Double
        public let bounds: CGRect
        public let axRole: String?
        public let axSubrole: String?
        public let isMinimized: Bool
        public let isHidden: Bool
        public let isOnActiveSpace: Bool
        public let isFullscreen: Bool

        public init(
            windowID: CGWindowID,
            pid: pid_t,
            ownerBundleID: String?,
            isRegularApp: Bool,
            layer: Int,
            alpha: Double = 1.0,
            bounds: CGRect,
            axRole: String? = "AXWindow",
            axSubrole: String? = "AXStandardWindow",
            isMinimized: Bool = false,
            isHidden: Bool = false,
            isOnActiveSpace: Bool = true,
            isFullscreen: Bool = false
        ) {
            self.windowID = windowID
            self.pid = pid
            self.ownerBundleID = ownerBundleID
            self.isRegularApp = isRegularApp
            self.layer = layer
            self.alpha = alpha
            self.bounds = bounds
            self.axRole = axRole
            self.axSubrole = axSubrole
            self.isMinimized = isMinimized
            self.isHidden = isHidden
            self.isOnActiveSpace = isOnActiveSpace
            self.isFullscreen = isFullscreen
        }
    }

    public static func shouldInclude(
        _ candidate: Candidate,
        excludedWindowIDs: Set<CGWindowID> = [],
        includeMinimized: Bool = true,
        includeHidden: Bool = false,
        includeFullscreen: Bool = false,
        includeAllSpaces: Bool = true
    ) -> Bool {
        guard candidate.windowID != kCGNullWindowID else { return false }
        guard !excludedWindowIDs.contains(candidate.windowID) else { return false }
        guard candidate.isRegularApp else { return false }

        if let bundleID = candidate.ownerBundleID, excludedBundleIdentifiers.contains(bundleID) {
            return false
        }

        // Only normal application window layer (0)
        guard candidate.layer == 0 else { return false }

        // Invisible sentinel windows
        if !candidate.isMinimized && !candidate.isHidden && candidate.alpha <= 0.01 {
            return false
        }

        if candidate.isMinimized && !includeMinimized {
            return false
        }

        if candidate.isHidden && !includeHidden {
            return false
        }

        if candidate.isFullscreen && !includeFullscreen {
            return false
        }

        if !candidate.isOnActiveSpace
            && !candidate.isMinimized
            && !candidate.isHidden
            && !candidate.isFullscreen
            && !includeAllSpaces {
            return false
        }

        // Reject non-window AX roles when known
        if let role = candidate.axRole, !role.isEmpty, role != "AXWindow" {
            return false
        }

        // Reject toolbars, popovers, sheets, floating panels when AX subrole is known
        if let subrole = candidate.axSubrole, !subrole.isEmpty, !acceptedAXSubroles.contains(subrole) {
            return false
        }

        // Reject tiny invisible / helper windows unless minimized (bounds can be collapsed when minimized)
        if !candidate.isMinimized {
            if candidate.bounds.width < minimumDimension || candidate.bounds.height < minimumDimension {
                return false
            }
        }

        return true
    }
}
