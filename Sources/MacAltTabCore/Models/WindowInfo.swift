import AppKit
import CoreGraphics
import Foundation

/// Identifies a switchable desktop window across applications and Spaces.
public struct WindowInfo: Identifiable, Hashable, Sendable {
    public let id: CGWindowID
    public let pid: pid_t
    public let appName: String
    public let bundleIdentifier: String?
    public let title: String
    public let frame: CGRect
    public let isMinimized: Bool
    public let isHidden: Bool
    public let isOnActiveSpace: Bool
    public let isFullscreen: Bool

    public init(
        id: CGWindowID,
        pid: pid_t,
        appName: String,
        bundleIdentifier: String? = nil,
        title: String,
        frame: CGRect = .zero,
        isMinimized: Bool = false,
        isHidden: Bool = false,
        isOnActiveSpace: Bool = true,
        isFullscreen: Bool = false
    ) {
        self.id = id
        self.pid = pid
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.title = title
        self.frame = frame
        self.isMinimized = isMinimized
        self.isHidden = isHidden
        self.isOnActiveSpace = isOnActiveSpace
        self.isFullscreen = isFullscreen
    }

    /// Display title falling back to app name when a window has no explicit title.
    public var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? appName : trimmed
    }

    /// Secondary subtitle (app name when window title differs).
    public var subtitle: String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == appName {
            return nil
        }
        return appName
    }
}

/// Runtime UI model combining immutable WindowInfo with live icon & thumbnail.
public struct SwitcherWindowItem: Identifiable {
    public let info: WindowInfo
    public let appIcon: NSImage
    public var thumbnail: NSImage?

    public var id: CGWindowID { info.id }

    public init(info: WindowInfo, appIcon: NSImage, thumbnail: NSImage? = nil) {
        self.info = info
        self.appIcon = appIcon
        self.thumbnail = thumbnail
    }
}
