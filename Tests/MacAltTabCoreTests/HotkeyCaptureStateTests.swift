import Carbon
import CoreGraphics
import Testing
@testable import MacAltTabCore

@Suite("Hotkey capture state")
struct HotkeyCaptureStateTests {
    @Test("Ordinary keys pass through and cancel when modifier release was missed", arguments: [
        kVK_Space, kVK_Return, kVK_LeftArrow, kVK_Escape
    ])
    func missedModifierRelease(keyCode: Int) {
        var state = HotkeyCaptureState()
        let trigger = state.handleEvent(type: .keyDown, keyCode: Int64(kVK_Tab), flags: .maskCommand)

        let nextKey = state.handleEvent(type: .keyDown, keyCode: Int64(keyCode))
        #expect(!nextKey.consumeEvent)
        #expect(nextKey.action == .cancel)
        #expect(nextKey.sessionID == trigger.sessionID)

        let delayedRelease = state.handleEvent(type: .flagsChanged)
        #expect(delayedRelease.action == nil)
        #expect(!delayedRelease.consumeEvent)
    }

    @Test("Interrupted tap drops pending actions and recovers on next shortcut", arguments: [
        CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput
    ])
    func interruptedTap(type: CGEventType) {
        var state = HotkeyCaptureState()
        let tab = Int64(kVK_Tab)
        let first = state.handleEvent(type: .keyDown, keyCode: tab, flags: .maskCommand)
        _ = state.handleEvent(type: .flagsChanged)
        let second = state.handleEvent(type: .keyDown, keyCode: tab, flags: .maskCommand)

        let interruption = state.handleEvent(type: type)
        #expect(interruption.tapInterrupted && !interruption.consumeEvent)
        #expect(!state.canDeliver(first.sessionID) && !state.canDeliver(second.sessionID))
        #expect(!state.handleEvent(type: .keyUp, keyCode: tab).consumeEvent)

        let ordinaryKey = state.handleEvent(type: .keyDown, keyCode: Int64(kVK_Space))
        #expect(ordinaryKey.action == nil && !ordinaryKey.consumeEvent)

        let resumed = state.handleEvent(type: .keyDown, keyCode: tab, flags: .maskCommand)
        #expect(resumed.consumeEvent && resumed.action == .triggerOrCycle(.forward))
        #expect(state.canDeliver(resumed.sessionID))
    }

    @Test("Ending an earlier session preserves a newer shortcut session")
    func staleSessionEnd() {
        var state = HotkeyCaptureState()
        let tab = Int64(kVK_Tab)
        let first = state.handleEvent(type: .keyDown, keyCode: tab, flags: .maskCommand)
        _ = state.handleEvent(type: .flagsChanged)
        let second = state.handleEvent(type: .keyDown, keyCode: tab, flags: .maskCommand)

        state.endSession(first.sessionID)
        #expect(!state.canDeliver(first.sessionID) && state.canDeliver(second.sessionID))

        let release = state.handleEvent(type: .flagsChanged)
        #expect(release.action == .commit && release.sessionID == second.sessionID && !release.consumeEvent)
    }

    @Test("Key-up capture follows the matching captured key down")
    func matchingKeyUp() {
        var state = HotkeyCaptureState()
        let tab = Int64(kVK_Tab), right = Int64(kVK_RightArrow), left = Int64(kVK_LeftArrow)
        #expect(!state.handleEvent(type: .keyDown, keyCode: left).consumeEvent)

        let trigger = state.handleEvent(type: .keyDown, keyCode: tab, flags: .maskCommand)
        #expect(state.handleEvent(type: .keyDown, keyCode: right, flags: .maskCommand).consumeEvent)
        #expect(!state.handleEvent(type: .keyUp, keyCode: left, flags: .maskCommand).consumeEvent)

        state.endSession(trigger.sessionID)
        #expect(state.handleEvent(type: .keyUp, keyCode: tab, flags: .maskCommand).consumeEvent)
        #expect(state.handleEvent(type: .keyUp, keyCode: right, flags: .maskCommand).consumeEvent)
        #expect(!state.handleEvent(type: .keyUp, keyCode: right, flags: .maskCommand).consumeEvent)
    }

    @Test("Disabling, reconfiguring or stopping dismisses the current session once")
    @MainActor
    func resetInterceptor() {
        let interceptor = HotkeyInterceptor()
        var actions: [HotkeyAction] = []
        interceptor.onAction = { actions.append($0) }

        interceptor.isSwitcherActive = true
        interceptor.isEnabled = false
        #expect(!interceptor.isSwitcherActive)

        interceptor.isEnabled = true
        interceptor.isSwitcherActive = true
        interceptor.triggerModifier = .option
        #expect(!interceptor.isSwitcherActive)

        interceptor.isSwitcherActive = true
        interceptor.stop()
        interceptor.stop()
        #expect(!interceptor.isSwitcherActive && interceptor.triggerModifier == .option && interceptor.isEnabled)
        #expect(actions == [.cancel, .cancel, .cancel])
    }
}
