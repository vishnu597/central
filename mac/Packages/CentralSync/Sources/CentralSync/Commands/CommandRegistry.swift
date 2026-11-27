import CentralCore
import Foundation
import Synchronization

public enum CommandRegistryError: Error, Sendable, Hashable {
    case duplicateCommand(CommandID)
    case unknownCommand(CommandID)
    case unavailable(CommandID)
}

public struct BindingConflict: Sendable, Hashable {
    public var binding: KeyBinding
    public var scope: CommandScope
    public var commandIDs: [CommandID]
}

public enum KeyResolution<Context: Sendable>: Sendable {
    /// The chords fully match an available command.
    case command(Command<Context>)
    /// The chords are a prefix of at least one sequence binding; wait for more keys.
    case pending
    case noMatch
}

public struct CommandMatch<Context: Sendable>: Sendable {
    public var command: Command<Context>
    public var score: Int
    public var binding: KeyBinding?
    public var isAvailable: Bool
}

/// The single source of truth for commands, shared by the ⌘K palette, the menu bar,
/// toolbars and keyboard handling. UI-framework-free and thread-safe.
///
/// Typical wiring:
/// - Menus: `descriptors(in:)` + `binding(for:)` → `NSMenuItem` key equivalents.
/// - Key handling: feed chords to `resolve(_:scope:context:)`.
/// - Palette: `search(_:context:)`, then `perform(_:context:)`.
/// - Preferences: `setBinding(_:for:)`, `resetBinding(for:)`, `conflicts()`.
public final class CommandRegistry<Context: Sendable>: Sendable {
    private struct State {
        var commands: [CommandID: Command<Context>] = [:]
        var order: [CommandID] = []
        var overrides: [CommandID: BindingOverride] = [:]
    }

    private let state: Mutex<State>
    private let bindingStore: (any KeyBindingStore)?

    /// Loads user overrides from `bindingStore` (if any). Overrides for commands that are
    /// registered later are kept and applied when they appear.
    public init(bindingStore: (any KeyBindingStore)? = nil) throws {
        self.bindingStore = bindingStore
        var initial = State()
        initial.overrides = try bindingStore?.loadOverrides() ?? [:]
        state = Mutex(initial)
    }

    // MARK: Registration

    public func register(_ command: Command<Context>) throws {
        try state.withLock { state in
            guard state.commands[command.id] == nil else {
                throw CommandRegistryError.duplicateCommand(command.id)
            }
            state.commands[command.id] = command
            state.order.append(command.id)
        }
    }

    public func register(_ commands: [Command<Context>]) throws {
        for command in commands { try register(command) }
    }

    public func unregister(_ id: CommandID) {
        state.withLock { state in
            state.commands[id] = nil
            state.order.removeAll { $0 == id }
        }
    }

    public func command(_ id: CommandID) -> Command<Context>? {
        state.withLock { $0.commands[id] }
    }

    /// All commands in registration order.
    public var commands: [Command<Context>] {
        state.withLock { state in state.order.compactMap { state.commands[$0] } }
    }

    public func descriptors(in category: CommandCategory? = nil) -> [CommandDescriptor] {
        commands.map(\.descriptor).filter { category == nil || $0.category == category }
    }

    public func availableCommands(in context: Context) -> [Command<Context>] {
        commands.filter { $0.isAvailable(context) }
    }

    // MARK: Bindings

    /// The effective binding: user override, else default.
    public func binding(for id: CommandID) -> KeyBinding? {
        state.withLock { state in Self.effectiveBinding(id, in: state) }
    }

    private static func effectiveBinding(_ id: CommandID, in state: State) -> KeyBinding? {
        switch state.overrides[id] {
        case .bound(let binding): return binding
        case .unbound: return nil
        case nil: return state.commands[id]?.descriptor.defaultBinding
        }
    }

    public var overrides: [CommandID: BindingOverride] { state.withLock { $0.overrides } }

    /// Sets (or with `nil`, removes) a command's shortcut and persists it. Returns the
    /// commands that now share the binding in an overlapping scope, so the UI can warn.
    @discardableResult
    public func setBinding(_ binding: KeyBinding?, for id: CommandID) throws -> [CommandID] {
        let (snapshot, conflicting) = try state.withLock { state -> ([CommandID: BindingOverride], [CommandID]) in
            guard let command = state.commands[id] else { throw CommandRegistryError.unknownCommand(id) }
            if binding == command.descriptor.defaultBinding {
                state.overrides[id] = nil
            } else {
                state.overrides[id] = binding.map(BindingOverride.bound) ?? .unbound
            }
            var conflicting: [CommandID] = []
            if let binding {
                for otherID in state.order where otherID != id {
                    guard let other = state.commands[otherID],
                        Self.effectiveBinding(otherID, in: state) == binding,
                        Self.scopesOverlap(other.descriptor.scope, command.descriptor.scope)
                    else { continue }
                    conflicting.append(otherID)
                }
            }
            return (state.overrides, conflicting)
        }
        try bindingStore?.saveOverrides(snapshot)
        return conflicting
    }

    public func resetBinding(for id: CommandID) throws {
        let snapshot = state.withLock { state in
            state.overrides[id] = nil
            return state.overrides
        }
        try bindingStore?.saveOverrides(snapshot)
    }

    public func resetAllBindings() throws {
        state.withLock { $0.overrides = [:] }
        try bindingStore?.saveOverrides([:])
    }

    /// Exported overrides (for "Export Shortcuts…") in the same JSON format as the store.
    public func exportOverrides() throws -> Data {
        try KeyBindingOverridesDocument(overrides).encoded()
    }

    public func importOverrides(_ data: Data) throws {
        let imported = try KeyBindingOverridesDocument.decode(data).bindingOverrides
        state.withLock { $0.overrides = imported }
        try bindingStore?.saveOverrides(imported)
    }

    /// Bindings shared by more than one command in overlapping scopes.
    public func conflicts() -> [BindingConflict] {
        state.withLock { state in
            var byBinding: [KeyBinding: [CommandID]] = [:]
            for id in state.order {
                if let binding = Self.effectiveBinding(id, in: state) { byBinding[binding, default: []].append(id) }
            }
            var result: [BindingConflict] = []
            for (binding, ids) in byBinding where ids.count > 1 {
                // Group into overlapping-scope clusters.
                for scope in CommandScope.allCases {
                    let members = ids.filter {
                        guard let commandScope = state.commands[$0]?.descriptor.scope else { return false }
                        return commandScope == scope || (commandScope == .global && scope != .global)
                    }
                    let hasScoped = members.contains { state.commands[$0]?.descriptor.scope == scope }
                    if members.count > 1, hasScoped {
                        result.append(BindingConflict(binding: binding, scope: scope, commandIDs: members))
                    }
                }
            }
            return result.sorted { ($0.binding.description, $0.scope.rawValue) < ($1.binding.description, $1.scope.rawValue) }
        }
    }

    private static func scopesOverlap(_ a: CommandScope, _ b: CommandScope) -> Bool {
        a == b || a == .global || b == .global
    }

    // MARK: Key handling

    /// Resolves typed chords in the focused `scope`. Scoped commands win over global
    /// ones; unavailable commands are skipped (so the key can fall through).
    public func resolve(_ chords: [KeyChord], scope: CommandScope, context: Context) -> KeyResolution<Context> {
        guard !chords.isEmpty else { return .noMatch }
        let candidates = state.withLock { state in
            state.order.compactMap { id -> (Command<Context>, KeyBinding)? in
                guard let command = state.commands[id], let binding = Self.effectiveBinding(id, in: state),
                    command.descriptor.scope == scope || command.descriptor.scope == .global
                else { return nil }
                return (command, binding)
            }
        }
        let exact = candidates.filter { $0.1.chords == chords && $0.0.isAvailable(context) }
        if let match = exact.first(where: { $0.0.descriptor.scope == scope }) ?? exact.first {
            return .command(match.0)
        }
        if candidates.contains(where: { $0.1.hasPrefix(chords) }) { return .pending }
        return .noMatch
    }

    // MARK: Palette

    /// Ranked palette results. Empty query lists available commands in registration order.
    public func search(
        _ query: String, context: Context, includeUnavailable: Bool = false, limit: Int = 50
    ) -> [CommandMatch<Context>] {
        let snapshot = state.withLock { state in
            state.order.compactMap { id in state.commands[id].map { ($0, Self.effectiveBinding(id, in: state)) } }
        }
        var matches: [(CommandMatch<Context>, Int)] = []
        for (index, (command, binding)) in snapshot.enumerated() where command.descriptor.showsInPalette {
            let available = command.isAvailable(context)
            guard available || includeUnavailable else { continue }
            let descriptor = command.descriptor
            var fields: [(text: String, weight: Int)] = [(descriptor.title, 0)]
            fields += descriptor.keywords.map { ($0, -60) }
            fields.append((descriptor.category.title, -250))
            guard var score = FuzzyMatcher.score(query, fields: fields) else { continue }
            if !available { score -= 1_000 }
            matches.append((CommandMatch(command: command, score: score, binding: binding, isAvailable: available), index))
        }
        return matches
            .sorted { $0.0.score != $1.0.score ? $0.0.score > $1.0.score : $0.1 < $1.1 }
            .prefix(limit)
            .map(\.0)
    }

    // MARK: Execution

    public func perform(_ id: CommandID, context: Context) async throws {
        guard let command = command(id) else { throw CommandRegistryError.unknownCommand(id) }
        guard command.isAvailable(context) else { throw CommandRegistryError.unavailable(id) }
        try await command.perform(context)
    }
}
