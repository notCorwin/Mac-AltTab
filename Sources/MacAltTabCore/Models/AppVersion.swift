import Foundation

/// Single entry point for reading the application's semantic version.
public enum AppVersion {
    /// Default version used when running outside an `.app` bundle (e.g. `swift run` or tests).
    public static let fallback = "1.0.0"

    /// Semantic version string (e.g. `"1.0.0"`), preferring `CFBundleShortVersionString` from `Bundle.main`.
    public static var current: String {
        version(from: .main)
    }

    /// Display string prefixed with `"v"` (e.g. `"v1.0.0"`).
    public static var display: String {
        "v\(current)"
    }

    public static func version(from bundle: Bundle) -> String {
        if let shortVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            let trimmed = shortVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return fallback
    }
}
