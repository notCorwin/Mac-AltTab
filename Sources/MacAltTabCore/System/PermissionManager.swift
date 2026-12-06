import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation

/// Monitors and requests required macOS permissions:
/// - Accessibility (required for global Cmd+Tab interception, window enumeration, and raising windows)
/// - Screen Recording (optional, enables live window preview thumbnails & richer cross-space titles)
@MainActor
public final class PermissionManager: ObservableObject {
    public static let shared = PermissionManager()

    @Published public private(set) var hasAccessibility: Bool = false
    @Published public private(set) var hasScreenRecording: Bool = false

    private var pollTimer: Timer?
    public var onAccessibilityGranted: (() -> Void)?

    public init() {
        refreshStatus()
    }

    public func refreshStatus() {
        let ax = AXIsProcessTrusted()
        let sr = CGPreflightScreenCaptureAccess()

        let newlyGrantedAX = !hasAccessibility && ax
        if hasAccessibility != ax {
            hasAccessibility = ax
        }
        if hasScreenRecording != sr {
            hasScreenRecording = sr
        }
        if newlyGrantedAX {
            onAccessibilityGranted?()
        }
    }

    /// Starts lightweight periodic polling until permissions are granted.
    public func startMonitoring(interval: TimeInterval = 1.5) {
        stopMonitoring()
        refreshStatus()
        pollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshStatus()
            }
        }
    }

    public func stopMonitoring() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// Triggers the macOS Accessibility prompt if not yet trusted.
    public func promptAccessibility() {
        // Avoid referencing the non-Sendable C global kAXTrustedCheckOptionPrompt directly under Swift 6
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key: kCFBooleanTrue as Any] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refreshStatus()
    }

    /// Triggers the macOS Screen Recording permission request.
    public func promptScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        refreshStatus()
    }

    /// Opens System Settings directly to Privacy & Security -> Accessibility.
    public func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Opens System Settings directly to Privacy & Security -> Screen Recording.
    public func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}
