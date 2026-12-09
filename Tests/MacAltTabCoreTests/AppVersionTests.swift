import Foundation
import Testing
@testable import MacAltTabCore

@Suite("AppVersion")
struct AppVersionTests {
    @Test("Fallback version matches root VERSION file")
    func fallbackMatchesVersionFile() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = testFileURL
            .deletingLastPathComponent() // MacAltTabCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let versionFile = repoRoot.appendingPathComponent("VERSION")
        let fileVersion = try String(contentsOf: versionFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        #expect(fileVersion == "1.1.0")
        #expect(AppVersion.fallback == fileVersion)
        #expect(AppVersion.display == "v\(AppVersion.current)")
    }
}
