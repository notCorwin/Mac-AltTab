import Carbon
import CoreGraphics
import Foundation

/// High-level actions emitted by the global hotkey interceptor.
public enum HotkeyAction: Equatable, Sendable {
    case triggerOrCycle(SwitchDirection)
    case navigate(NavigationDirection)
    case commit
    case cancel
    case closeSelectedWindow
    case minimizeSelectedWindow
    case hideSelectedApp
    case quitSelectedApp
}

/// Pure event classification logic for unit testing and deterministic CGEvent handling.
public enum HotkeyEventEvaluator {
    public struct Evaluation: Equatable, Sendable {
        public let action: HotkeyAction?
        public let consumeEvent: Bool

        public init(action: HotkeyAction?, consumeEvent: Bool) {
            self.action = action
            self.consumeEvent = consumeEvent
        }
    }

    public static func requiredFlag(for modifier: TriggerModifier) -> CGEventFlags {
        switch modifier {
        case .command: return .maskCommand
        case .option: return .maskAlternate
        }
    }

    public static func forbiddenFlags(for modifier: TriggerModifier) -> CGEventFlags {
        switch modifier {
        case .command: return [.maskAlternate, .maskControl]
        case .option: return [.maskCommand, .maskControl]
        }
    }

    /// Evaluates a keyDown, keyUp, or flagsChanged event against current switcher state.
    public static func evaluate(
        eventType: CGEventType,
        keyCode: Int64,
        flags: CGEventFlags,
        triggerModifier: TriggerModifier,
        isSwitcherActive: Bool,
        isEnabled: Bool
    ) -> Evaluation {
        guard isEnabled else {
            return Evaluation(action: nil, consumeEvent: false)
        }

        let triggerFlag = requiredFlag(for: triggerModifier)
        let forbidden = forbiddenFlags(for: triggerModifier)
        let hasTrigger = flags.contains(triggerFlag)
        let hasForbidden = !flags.intersection(forbidden).isEmpty

        if eventType == .flagsChanged {
            if isSwitcherActive && !hasTrigger {
                return Evaluation(action: .commit, consumeEvent: false)
            }
            return Evaluation(action: nil, consumeEvent: false)
        }

        if eventType == .keyUp {
            if isSwitcherActive && keyCode == Int64(kVK_Tab) {
                return Evaluation(action: nil, consumeEvent: true)
            }
            return Evaluation(action: nil, consumeEvent: false)
        }

        guard eventType == .keyDown else {
            return Evaluation(action: nil, consumeEvent: false)
        }

        // Trigger or cycle on Trigger + [Shift] + Tab
        if keyCode == Int64(kVK_Tab) && hasTrigger && !hasForbidden {
            let direction: SwitchDirection = flags.contains(.maskShift) ? .backward : .forward
            return Evaluation(action: .triggerOrCycle(direction), consumeEvent: true)
        }

        // Remaining shortcuts only apply while the switcher HUD is active
        guard isSwitcherActive else {
            return Evaluation(action: nil, consumeEvent: false)
        }

        switch Int(keyCode) {
        case kVK_Escape:
            return Evaluation(action: .cancel, consumeEvent: true)
        case kVK_ANSI_Period where hasTrigger:
            return Evaluation(action: .cancel, consumeEvent: true)
        case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Space:
            return Evaluation(action: .commit, consumeEvent: true)
        case kVK_LeftArrow:
            return Evaluation(action: .navigate(.left), consumeEvent: true)
        case kVK_RightArrow:
            return Evaluation(action: .navigate(.right), consumeEvent: true)
        case kVK_UpArrow:
            return Evaluation(action: .navigate(.up), consumeEvent: true)
        case kVK_DownArrow:
            return Evaluation(action: .navigate(.down), consumeEvent: true)
        case kVK_ANSI_W where hasTrigger && !hasForbidden:
            return Evaluation(action: .closeSelectedWindow, consumeEvent: true)
        case kVK_ANSI_M where hasTrigger && !hasForbidden:
            return Evaluation(action: .minimizeSelectedWindow, consumeEvent: true)
        case kVK_ANSI_H where hasTrigger && !hasForbidden:
            return Evaluation(action: .hideSelectedApp, consumeEvent: true)
        case kVK_ANSI_Q where hasTrigger && !hasForbidden:
            return Evaluation(action: .quitSelectedApp, consumeEvent: true)
        default:
            return Evaluation(action: nil, consumeEvent: false)
        }
    }
}

/// Manages a session-level CGEventTap that intercepts Cmd+Tab (or Option+Tab) before macOS handles it.
@MainActor
public final class HotkeyInterceptor {
    public var isEnabled: Bool = true
    public var triggerModifier: TriggerModifier = .command
    public var isSwitcherActive: Bool = false

    public var onAction: ((HotkeyAction) -> Void)?
    public var onActionWithTimestamp: ((HotkeyAction, UInt64) -> Void)?
    public var onTriggerModifierDown: (() -> Void)?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var wasTriggerModifierDown: Bool = false

    public var isRunning: Bool {
        eventTap != nil
    }

    public init() {}

    @discardableResult
    public func start() -> Bool {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
            return true
        }

        let mask =
            (CGEventMask(1) << CGEventType.keyDown.rawValue) |
            (CGEventMask(1) << CGEventType.keyUp.rawValue) |
            (CGEventMask(1) << CGEventType.flagsChanged.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: hotkeyTapCallback,
            userInfo: refcon
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        return true
    }

    public func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }

    fileprivate func handleEvent(
        type: CGEventType,
        keyCode: Int64,
        flags: CGEventFlags,
        timestampNs: UInt64
    ) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return false
        }

        // Speculative rising-edge detection of trigger modifier (e.g. Command down ~30-150ms before Tab)
        if type == .flagsChanged && isEnabled {
            let triggerFlag = HotkeyEventEvaluator.requiredFlag(for: triggerModifier)
            let forbidden = HotkeyEventEvaluator.forbiddenFlags(for: triggerModifier)
            let isDownCleanly = flags.contains(triggerFlag) && flags.intersection(forbidden).isEmpty
            if isDownCleanly && !wasTriggerModifierDown && !isSwitcherActive {
                let preHandler = onTriggerModifierDown
                DispatchQueue.main.async {
                    preHandler?()
                }
            }
            wasTriggerModifierDown = flags.contains(triggerFlag)
        }

        let evaluation = HotkeyEventEvaluator.evaluate(
            eventType: type,
            keyCode: keyCode,
            flags: flags,
            triggerModifier: triggerModifier,
            isSwitcherActive: isSwitcherActive,
            isEnabled: isEnabled
        )

        if let action = evaluation.action {
            // Mark active synchronously on initial trigger so fast follow-up keyUps / modifier releases
            // are immediately captured by the tap.
            if case .triggerOrCycle = action {
                isSwitcherActive = true
            } else if action == .commit || action == .cancel {
                isSwitcherActive = false
            }

            // Dispatch asynchronously on next main turn to keep CGEventTap callback latency sub-millisecond
            let handler = onAction
            let timedHandler = onActionWithTimestamp
            DispatchQueue.main.async {
                if let timedHandler {
                    timedHandler(action, timestampNs)
                } else {
                    handler?(action)
                }
            }
        }

        return evaluation.consumeEvent
    }
}

private func hotkeyTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    let timestampNs = DispatchTime.now().uptimeNanoseconds
    guard let refcon else {
        return Unmanaged.passUnretained(event)
    }
    let interceptor = Unmanaged<HotkeyInterceptor>.fromOpaque(refcon).takeUnretainedValue()
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    let flags = event.flags
    let shouldConsume = MainActor.assumeIsolated {
        interceptor.handleEvent(type: type, keyCode: keyCode, flags: flags, timestampNs: timestampNs)
    }
    return shouldConsume ? nil : Unmanaged.passUnretained(event)
}
