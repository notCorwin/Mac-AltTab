import Combine
import Foundation

public enum TriggerModifier: String, CaseIterable, Identifiable, Sendable {
    case command = "command"
    case option = "option"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .command: return "⌘ Command + Tab"
        case .option: return "⌥ Option + Tab"
        }
    }

    public var symbol: String {
        switch self {
        case .command: return "⌘"
        case .option: return "⌥"
        }
    }
}

public enum SwitcherScreenTarget: String, CaseIterable, Identifiable, Sendable {
    case mouseScreen = "mouse"
    case mainScreen = "main"
    case activeWindowScreen = "active"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .mouseScreen: return "鼠标所在屏幕"
        case .mainScreen: return "主屏幕"
        case .activeWindowScreen: return "当前窗口所在屏幕"
        }
    }
}

public enum CardSizePreset: String, CaseIterable, Identifiable, Sendable {
    case compact = "compact"
    case regular = "regular"
    case large = "large"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .compact: return "紧凑"
        case .regular: return "标准"
        case .large: return "大卡片"
        }
    }

    public var cardWidth: CGFloat {
        switch self {
        case .compact: return 196
        case .regular: return 236
        case .large: return 280
        }
    }

    public var thumbnailHeight: CGFloat {
        switch self {
        case .compact: return 112
        case .regular: return 138
        case .large: return 166
        }
    }
}

/// Persistent user configuration backed by UserDefaults.
@MainActor
public final class AppPreferences: ObservableObject {
    public static let shared = AppPreferences()

    private enum Keys {
        static let isEnabled = "MacAltTab.isEnabled"
        static let triggerModifier = "MacAltTab.triggerModifier"
        static let showThumbnails = "MacAltTab.showThumbnails"
        static let includeMinimized = "MacAltTab.includeMinimized"
        static let minimizedAtEnd = "MacAltTab.minimizedAtEnd"
        static let includeAllSpaces = "MacAltTab.includeAllSpaces"
        static let screenTarget = "MacAltTab.screenTarget"
        static let cardSize = "MacAltTab.cardSize"
        static let showDelayMs = "MacAltTab.showDelayMs"
    }

    private let defaults: UserDefaults

    @Published public var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Keys.isEnabled) }
    }

    @Published public var triggerModifier: TriggerModifier {
        didSet { defaults.set(triggerModifier.rawValue, forKey: Keys.triggerModifier) }
    }

    @Published public var showThumbnails: Bool {
        didSet { defaults.set(showThumbnails, forKey: Keys.showThumbnails) }
    }

    @Published public var includeMinimized: Bool {
        didSet { defaults.set(includeMinimized, forKey: Keys.includeMinimized) }
    }

    @Published public var minimizedAtEnd: Bool {
        didSet { defaults.set(minimizedAtEnd, forKey: Keys.minimizedAtEnd) }
    }

    @Published public var includeAllSpaces: Bool {
        didSet { defaults.set(includeAllSpaces, forKey: Keys.includeAllSpaces) }
    }

    @Published public var screenTarget: SwitcherScreenTarget {
        didSet { defaults.set(screenTarget.rawValue, forKey: Keys.screenTarget) }
    }

    @Published public var cardSize: CardSizePreset {
        didSet { defaults.set(cardSize.rawValue, forKey: Keys.cardSize) }
    }

    /// Delay (ms) before showing the HUD so quick Cmd+Tab flips feel instantaneous.
    @Published public var showDelayMs: Int {
        didSet { defaults.set(showDelayMs, forKey: Keys.showDelayMs) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isEnabled = defaults.object(forKey: Keys.isEnabled) as? Bool ?? true
        self.triggerModifier = TriggerModifier(rawValue: defaults.string(forKey: Keys.triggerModifier) ?? "") ?? .command
        self.showThumbnails = defaults.object(forKey: Keys.showThumbnails) as? Bool ?? true
        self.includeMinimized = defaults.object(forKey: Keys.includeMinimized) as? Bool ?? true
        self.minimizedAtEnd = defaults.object(forKey: Keys.minimizedAtEnd) as? Bool ?? true
        self.includeAllSpaces = defaults.object(forKey: Keys.includeAllSpaces) as? Bool ?? true
        self.screenTarget = SwitcherScreenTarget(rawValue: defaults.string(forKey: Keys.screenTarget) ?? "") ?? .mouseScreen
        self.cardSize = CardSizePreset(rawValue: defaults.string(forKey: Keys.cardSize) ?? "") ?? .regular
        self.showDelayMs = defaults.object(forKey: Keys.showDelayMs) as? Int ?? 60
    }
}
