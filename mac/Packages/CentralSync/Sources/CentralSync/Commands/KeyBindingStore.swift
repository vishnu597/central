import CentralCore
import Foundation
import Synchronization

/// A user's customization of one command's shortcut.
public enum BindingOverride: Hashable, Sendable {
    case bound(KeyBinding)
    /// The user removed the default shortcut.
    case unbound
}

/// Where user-overridden bindings are persisted.
public protocol KeyBindingStore: Sendable {
    func loadOverrides() throws -> [CommandID: BindingOverride]
    func saveOverrides(_ overrides: [CommandID: BindingOverride]) throws
}

/// On-disk format:
/// ```json
/// { "version": 1, "overrides": { "mailbox.archive": "y", "mailbox.trash": null } }
/// ```
/// Only differences from the defaults are stored, so changing a default in a later app
/// version reaches every user who hadn't customized that command.
public struct KeyBindingOverridesDocument: Codable, Sendable, Hashable {
    public static let currentVersion = 1

    public var version: Int
    public var overrides: [String: KeyBinding?]

    public init(_ overrides: [CommandID: BindingOverride]) {
        version = Self.currentVersion
        var encoded: [String: KeyBinding?] = [:]
        for (id, override) in overrides {
            switch override {
            case .bound(let binding): encoded[id.rawValue] = .some(binding)
            case .unbound: encoded[id.rawValue] = .some(nil)
            }
        }
        self.overrides = encoded
    }

    public var bindingOverrides: [CommandID: BindingOverride] {
        var result: [CommandID: BindingOverride] = [:]
        for (key, value) in overrides {
            result[CommandID(key)] = value.map(BindingOverride.bound) ?? .unbound
        }
        return result
    }

    public static func decode(_ data: Data) throws -> KeyBindingOverridesDocument {
        try JSONDecoder().decode(KeyBindingOverridesDocument.self, from: data)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

/// Stores overrides as JSON at `url` (e.g. `~/Library/Application Support/Central/keybindings.json`).
public final class JSONFileKeyBindingStore: KeyBindingStore {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func loadOverrides() throws -> [CommandID: BindingOverride] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try KeyBindingOverridesDocument.decode(Data(contentsOf: url)).bindingOverrides
    }

    public func saveOverrides(_ overrides: [CommandID: BindingOverride]) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try KeyBindingOverridesDocument(overrides).encoded().write(to: url, options: .atomic)
    }
}

public final class InMemoryKeyBindingStore: KeyBindingStore {
    private let storage: Mutex<[CommandID: BindingOverride]>

    public init(_ overrides: [CommandID: BindingOverride] = [:]) {
        storage = Mutex(overrides)
    }

    public func loadOverrides() throws -> [CommandID: BindingOverride] { storage.withLock { $0 } }

    public func saveOverrides(_ overrides: [CommandID: BindingOverride]) throws {
        storage.withLock { $0 = overrides }
    }
}
