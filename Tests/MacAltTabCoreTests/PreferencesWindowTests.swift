import AppKit
import SwiftUI
import Testing
@testable import MacAltTabCore

@MainActor
struct PreferencesWindowTests {
    @Test("Settings fit their content and keep the same width on short displays")
    func adaptiveWindowSize() throws {
        _ = NSApplication.shared
        let suite = "MacAltTab.Tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = PreferencesWindowController(
            preferences: AppPreferences(defaults: defaults),
            permissions: PermissionManager()
        )
        let window = controller.window
        let hosting = try #require(window.contentViewController as? NSHostingController<PreferencesView>)
        #expect(!window.styleMask.contains(.resizable))
        #expect(window.styleMask.contains(.closable))
        #expect(window.styleMask.contains(.miniaturizable))

        let proposal = NSSize(width: 800, height: 1200)
        hosting.rootView.maxContentHeight = nil
        let natural = hosting.sizeThatFits(in: proposal)
        #expect(natural.width == 540)
        #expect(natural.height < proposal.height)

        let titlebarHeight = window.frame.height - window.contentLayoutRect.height
        hosting.rootView.maxContentHeight = 320
        let compact = hosting.sizeThatFits(in: proposal)
        #expect(compact.width == natural.width)
        #expect(compact.height < natural.height)
        #expect(compact.height == 320 + titlebarHeight)

        hosting.rootView.maxContentHeight = nil
        #expect(hosting.sizeThatFits(in: proposal) == natural)
    }
}
