import CentralCore
import Foundation

public struct CommandID: StringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// Palette / menu grouping.
public struct CommandCategory: StringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let navigation: CommandCategory = "navigation"
    public static let mailbox: CommandCategory = "mailbox"
    public static let compose: CommandCategory = "compose"
    public static let search: CommandCategory = "search"
    public static let view: CommandCategory = "view"
    public static let account: CommandCategory = "account"
    public static let application: CommandCategory = "application"

    public var title: String {
        switch self {
        case .navigation: "Navigation"
        case .mailbox: "Mailbox"
        case .compose: "Compose"
        case .search: "Search"
        case .view: "View"
        case .account: "Accounts"
        case .application: "Central"
        default: rawValue.capitalized
        }
    }
}

/// Where a shortcut is active. Scoped bindings shadow global ones; the same key can be
/// bound in different non-global scopes without conflict (e.g. `escape`).
public enum CommandScope: String, Hashable, Codable, Sendable, CaseIterable {
    case global
    case conversationList
    case reader
    case composer
}

/// Static, UI-framework-free description of a command.
public struct CommandDescriptor: Hashable, Sendable, Identifiable {
    public var id: CommandID
    public var title: String
    public var category: CommandCategory
    public var defaultBinding: KeyBinding?
    public var scope: CommandScope
    /// Extra search terms for the palette ("delete" finds Trash).
    public var keywords: [String]
    public var showsInPalette: Bool

    public init(
        id: CommandID,
        title: String,
        category: CommandCategory,
        defaultBinding: KeyBinding? = nil,
        scope: CommandScope = .global,
        keywords: [String] = [],
        showsInPalette: Bool = true
    ) {
        self.id = id
        self.title = title
        self.category = category
        self.defaultBinding = defaultBinding
        self.scope = scope
        self.keywords = keywords
        self.showsInPalette = showsInPalette
    }
}

/// A runnable command. `Context` is whatever the app passes describing the current
/// UI state (selection, focused pane, online…), so availability is a pure function.
public struct Command<Context: Sendable>: Sendable, Identifiable {
    public var descriptor: CommandDescriptor
    public var isAvailable: @Sendable (Context) -> Bool
    public var perform: @Sendable (Context) async throws -> Void

    public init(
        _ descriptor: CommandDescriptor,
        isAvailable: @escaping @Sendable (Context) -> Bool = { _ in true },
        perform: @escaping @Sendable (Context) async throws -> Void
    ) {
        self.descriptor = descriptor
        self.isAvailable = isAvailable
        self.perform = perform
    }

    public var id: CommandID { descriptor.id }
    public var title: String { descriptor.title }
}
