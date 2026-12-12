import Carbon
import CoreGraphics
import Foundation
import os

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

    fileprivate var endsSession: Bool { self == .commit || self == .cancel }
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
        modifier == .command ? .maskCommand : .maskAlternate
    }

    public static func forbiddenFlags(for modifier: TriggerModifier) -> CGEventFlags {
        modifier == .command ? [.maskAlternate, .maskControl] : [.maskCommand, .maskControl]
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
        let pass = Evaluation(action: nil, consumeEvent: false)
        guard isEnabled else { return pass }

        let hasTrigger = flags.contains(requiredFlag(for: triggerModifier))
        let hasForbidden = !flags.intersection(forbiddenFlags(for: triggerModifier)).isEmpty

        if isSwitcherActive && !hasTrigger {
            if eventType == .flagsChanged { return Evaluation(action: .commit, consumeEvent: false) }
            // Missed modifier release: dismiss without consuming ordinary input.
            if eventType == .keyDown || eventType == .keyUp { return Evaluation(action: .cancel, consumeEvent: false) }
        }
        guard eventType == .keyDown, !hasForbidden else { return pass }

        if keyCode == Int64(kVK_Tab) && hasTrigger {
            return Evaluation(action: .triggerOrCycle(flags.contains(.maskShift) ? .backward : .forward), consumeEvent: true)
        }
        guard isSwitcherActive else { return pass }

        let action: HotkeyAction? = switch Int(keyCode) {
        case kVK_Escape, kVK_ANSI_Period: .cancel
        case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Space: .commit
        case kVK_LeftArrow: .navigate(.left)
        case kVK_RightArrow: .navigate(.right)
        case kVK_UpArrow: .navigate(.up)
        case kVK_DownArrow: .navigate(.down)
        case kVK_ANSI_W: .closeSelectedWindow
        case kVK_ANSI_M: .minimizeSelectedWindow
        case kVK_ANSI_H: .hideSelectedApp
        case kVK_ANSI_Q: .quitSelectedApp
        default: nil
        }
        return Evaluation(action: action, consumeEvent: action != nil)
    }
}

struct HotkeyCaptureState: Sendable {
    struct Output: Sendable {
        var action: HotkeyAction?
        var sessionID: UInt64 = 0
        var consumeEvent = false
        var triggerModifierDown = false
        var tapInterrupted = false
    }

    var isEnabled = true
    var triggerModifier: TriggerModifier = .command
    var isSwitcherActive = false
    private(set) var sessionID: UInt64 = 0
    private var invalidatedThrough: UInt64 = 0
    private var consumedKeys: Set<Int64> = []
    private var wasTriggerModifierDown = false

    mutating func beginSession() -> UInt64 {
        if !isSwitcherActive {
            isSwitcherActive = true
            sessionID += 1
        }
        return sessionID
    }

    mutating func endSession(_ id: UInt64) {
        invalidatedThrough = max(invalidatedThrough, id)
        if sessionID == id { isSwitcherActive = false }
    }

    func canDeliver(_ id: UInt64) -> Bool { id > invalidatedThrough }

    mutating func reset() {
        endSession(sessionID)
        consumedKeys.removeAll()
        wasTriggerModifierDown = false
    }

    mutating func handleEvent(type: CGEventType, keyCode: Int64 = 0, flags: CGEventFlags = []) -> Output {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            reset()
            return Output(tapInterrupted: true)
        }
        guard isEnabled else { return Output() }

        var output = Output()
        let isDown = flags.contains(HotkeyEventEvaluator.requiredFlag(for: triggerModifier))
        if type == .flagsChanged {
            let isClean = flags.intersection(HotkeyEventEvaluator.forbiddenFlags(for: triggerModifier)).isEmpty
            output.triggerModifierDown = isDown && isClean && !wasTriggerModifierDown && !isSwitcherActive
        }
        wasTriggerModifierDown = isDown

        let evaluation = HotkeyEventEvaluator.evaluate(
            eventType: type, keyCode: keyCode, flags: flags,
            triggerModifier: triggerModifier, isSwitcherActive: isSwitcherActive, isEnabled: true
        )

        if type == .keyUp {
            output.consumeEvent = consumedKeys.remove(keyCode) != nil
        } else if type == .keyDown {
            if case .triggerOrCycle = evaluation.action { _ = beginSession() }
            if evaluation.consumeEvent { consumedKeys.insert(keyCode) } else { consumedKeys.remove(keyCode) }
            output.consumeEvent = evaluation.consumeEvent
        }

        if let action = evaluation.action, isSwitcherActive {
            output.action = action
            output.sessionID = sessionID
            if action.endsSession { isSwitcherActive = false }
        }
        return output
    }
}

/// Intercepts Cmd+Tab (or Option+Tab) on a dedicated thread and delivers switcher actions on the main actor.
@MainActor
public final class HotkeyInterceptor {
    private var capture = OSAllocatedUnfairLock(initialState: HotkeyCaptureState())
    private var eventTap: HotkeyTap?
    private var presentedSessionID: UInt64?

    public var isEnabled: Bool {
        get { capture.withLock { $0.isEnabled } }
        set { updateConfig(ifChanged: newValue != isEnabled) { $0.isEnabled = newValue } }
    }

    public var triggerModifier: TriggerModifier {
        get { capture.withLock { $0.triggerModifier } }
        set { updateConfig(ifChanged: newValue != triggerModifier) { $0.triggerModifier = newValue } }
    }

    public var isSwitcherActive: Bool {
        get { capture.withLock { $0.isSwitcherActive } }
        set {
            if newValue {
                presentedSessionID = capture.withLock { $0.beginSession() }
            } else if let sid = presentedSessionID {
                presentedSessionID = nil
                capture.withLock { $0.endSession(sid) }
            }
        }
    }

    public var onAction: ((HotkeyAction) -> Void)?
    public var onTriggerModifierDown: (() -> Void)?
    public var isRunning: Bool { eventTap?.isRunning == true }

    public init() {}
    deinit { eventTap?.stop() }

    @discardableResult
    public func start() -> Bool {
        if isRunning { return true }
        if eventTap != nil { stop() }
        let tap = HotkeyTap(capture: capture) { [weak self] tap, output in
            self?.deliver(output, from: tap)
        }
        guard tap.start() else { return false }
        eventTap = tap
        return true
    }

    public func stop() {
        var next = HotkeyCaptureState()
        (next.isEnabled, next.triggerModifier) = (isEnabled, triggerModifier)
        eventTap?.stop()
        eventTap = nil
        capture = OSAllocatedUnfairLock(initialState: next)
        cancelPresentedSession()
    }

    private func updateConfig(ifChanged: Bool, _ mutate: @Sendable (inout HotkeyCaptureState) -> Void) {
        guard ifChanged else { return }
        capture.withLock { $0.reset(); mutate(&$0) }
        cancelPresentedSession()
    }

    private func cancelPresentedSession() {
        guard presentedSessionID != nil else { return }
        presentedSessionID = nil
        onAction?(.cancel)
    }

    private func deliver(_ output: HotkeyCaptureState.Output, from tap: HotkeyTap) {
        guard eventTap === tap else { return }
        if output.tapInterrupted { cancelPresentedSession(); return }
        if output.triggerModifierDown { onTriggerModifierDown?() }
        guard let action = output.action, capture.withLock({ $0.canDeliver(output.sessionID) }) else { return }

        if case .triggerOrCycle = action { presentedSessionID = output.sessionID }
        guard presentedSessionID == output.sessionID else { return }
        if action.endsSession { isSwitcherActive = false }
        onAction?(action)
    }
}

private final class HotkeyTap: Sendable {
    private let state = OSAllocatedUnfairLock<(port: CFMachPort, source: CFRunLoopSource, runLoop: CFRunLoop?)?>(uncheckedState: nil)
    private let capture: OSAllocatedUnfairLock<HotkeyCaptureState>
    private let onOutput: @MainActor @Sendable (HotkeyTap, HotkeyCaptureState.Output) -> Void

    var isRunning: Bool {
        guard let current = state.withLockUnchecked({ $0 }), CFMachPortIsValid(current.port) else { return false }
        return current.runLoop == nil || CGEvent.tapIsEnabled(tap: current.port)
    }

    init(
        capture: OSAllocatedUnfairLock<HotkeyCaptureState>,
        onOutput: @escaping @MainActor @Sendable (HotkeyTap, HotkeyCaptureState.Output) -> Void
    ) {
        self.capture = capture
        self.onOutput = onOutput
    }

    func start() -> Bool {
        let mask =
            (CGEventMask(1) << CGEventType.keyDown.rawValue) |
            (CGEventMask(1) << CGEventType.keyUp.rawValue) |
            (CGEventMask(1) << CGEventType.flagsChanged.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let tap = Unmanaged<HotkeyTap>.fromOpaque(refcon).takeUnretainedValue()
                return tap.shouldConsume(type: type, event: event) ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }

        CGEvent.tapEnable(tap: tap, enable: false)
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }

        state.withLockUnchecked { $0 = (tap, source, nil) }
        let thread = Thread { [self] in run() }
        thread.name = "Mac AltTab keyboard event tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        return true
    }

    func stop() {
        capture.withLock { $0.isEnabled = false }
        guard let prev = takeState() else { return }
        if CFMachPortIsValid(prev.port) { CGEvent.tapEnable(tap: prev.port, enable: false) }
        CFMachPortInvalidate(prev.port)
        if let runLoop = prev.runLoop {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(CFRunLoopGetCurrent()) }
            CFRunLoopWakeUp(runLoop)
        }
    }

    private func takeState() -> (port: CFMachPort, source: CFRunLoopSource, runLoop: CFRunLoop?)? {
        state.withLockUnchecked { current in defer { current = nil }; return current }
    }

    private func run() {
        let runLoop = CFRunLoopGetCurrent()!
        let installed = state.withLockUnchecked { current -> Bool in
            guard let tap = current?.port, let source = current?.source else { return false }
            CFRunLoopAddSource(runLoop, source, .defaultMode)
            current?.runLoop = runLoop
            CGEvent.tapEnable(tap: tap, enable: true)
            return true
        }
        guard installed else { return }
        CFRunLoopRun()

        // Unexpected exit (e.g., port invalidated by macOS): clean up and cancel active session.
        guard let prev = takeState() else { return }
        CFMachPortInvalidate(prev.port)
        capture.withLock { $0.reset() }
        DispatchQueue.main.async { [self] in onOutput(self, .init(tapInterrupted: true)) }
    }

    func shouldConsume(type: CGEventType, event: CGEvent) -> Bool {
        let isKey = type == .keyDown || type == .keyUp
        let keyCode = isKey ? event.getIntegerValueField(.keyboardEventKeycode) : 0
        let flags = isKey || type == .flagsChanged ? event.flags : []
        let output = capture.withLock { $0.handleEvent(type: type, keyCode: keyCode, flags: flags) }
        if output.tapInterrupted {
            state.withLockUnchecked { if let tap = $0?.port { CGEvent.tapEnable(tap: tap, enable: true) } }
        }
        if output.action != nil || output.triggerModifierDown || output.tapInterrupted {
            DispatchQueue.main.async { [self] in onOutput(self, output) }
        }
        return output.consumeEvent
    }
}
