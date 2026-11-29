import Foundation

/// Where a command's binding lives.
///
/// - `key`: Superhuman-style keys (`e`, `g i`, `⇧I`) handled by the window's
///   key router. They never fire while you're typing in a field.
/// - `menu`: the menu bar key equivalent (`⌘N`). Always a ⌘ or ⌃ chord, and
///   works anywhere in the app, including while typing.
public enum KeyBindingSlot: String, Codable, Sendable, CaseIterable {
    case key, menu
}

/// When a command's key binding can fire. Commands in scopes that can never
/// be active together may share a key: `esc` clears a selection *or* leaves
/// focused reading.
public enum KeyBindingScope: String, Sendable, CaseIterable {
    /// The mailbox panes (list, reader, sidebar). Overlaps every other scope.
    case mailbox
    /// Only while conversations are multi-selected.
    case selection
    /// Only in focused reading.
    case focusedReading

    public func overlaps(_ other: KeyBindingScope) -> Bool {
        self == other || self == .mailbox || other == .mailbox
    }

    /// Narrower scopes win when more than one command matches a key.
    var specificity: Int { self == .mailbox ? 0 : 1 }
}

/// A command's slot: the unit that gets bound, overridden and reset.
public struct KeyBindingRef: Hashable, Sendable, CustomStringConvertible {
    public let commandID: String
    public let slot: KeyBindingSlot

    public init(_ commandID: String, _ slot: KeyBindingSlot) {
        self.commandID = commandID
        self.slot = slot
    }

    /// `archive.key`, `palette.menu`: the persisted key.
    public var description: String { "\(commandID).\(slot.rawValue)" }

    init?(stored: String) {
        guard let dot = stored.lastIndex(of: "."),
              let slot = KeyBindingSlot(rawValue: String(stored[stored.index(after: dot)...])) else { return nil }
        self.init(String(stored[..<dot]), slot)
    }
}

/// A command's default bindings. The app's command table supplies titles and
/// icons; this only knows ids, scopes and keys.
public struct KeyBindingDefinition: Sendable, Equatable {
    public let id: String
    public let scope: KeyBindingScope
    public let key: KeyBinding?
    public let menu: KeyBinding?
    /// Extra default keys (`y` also archives). They stop working once the
    /// command's key is customised, or when another command claims them.
    public let alternates: [KeyBinding]

    public init(_ id: String, scope: KeyBindingScope = .mailbox, key: KeyBinding? = nil, menu: KeyBinding? = nil,
                alternates: [KeyBinding] = []) {
        self.id = id
        self.scope = scope
        self.key = key
        self.menu = menu
        self.alternates = alternates
    }

    public func binding(_ slot: KeyBindingSlot) -> KeyBinding? {
        slot == .key ? key : menu
    }
}

/// Why a binding can't be used at all.
public enum KeyBindingProblem: Error, Equatable, Sendable {
    case unknownCommand
    case empty
    /// Sequences are at most two keys.
    case tooLong
    /// Each key in a sequence must be a plain key (no ⌘, ⌃ or ⌥).
    case sequenceNeedsPlainKeys
    /// Menu shortcuts must use ⌘ or ⌃, or they'd fire while typing.
    case menuNeedsCommandOrControl
    /// macOS or every Mac app already uses it (the name says for what).
    case reserved(String)

    public var message: String {
        switch self {
        case .unknownCommand: "That command doesn't exist."
        case .empty: "Press a key to record a shortcut."
        case .tooLong: "Sequences can be at most two keys."
        case .sequenceNeedsPlainKeys: "Sequences use plain keys, without ⌘, ⌃ or ⌥."
        case .menuNeedsCommandOrControl: "Menu shortcuts need ⌘ or ⌃."
        case .reserved(let what): "Reserved by macOS for \(what)."
        }
    }
}

/// Another command already uses (part of) the binding.
public struct KeyBindingConflict: Hashable, Sendable {
    public enum Kind: Sendable {
        /// Exactly the same keys.
        case same
        /// One is a single key that starts the other's sequence, so the
        /// sequence could never be typed (`g` vs `g i`).
        case prefix
    }
    public let ref: KeyBindingRef
    public let binding: KeyBinding
    public let kind: Kind
}

public enum KeyBindingCheck: Equatable, Sendable {
    case ok
    case unchanged
    case problem(KeyBindingProblem)
    case conflicts([KeyBindingConflict])
}

public enum KeyBindingResolution: Sendable {
    /// Unbind the other command(s).
    case replace
    /// Give the other command this one's previous binding.
    case swap
}

public enum KeyBindingAssignmentError: Error, Equatable, Sendable {
    case problem(KeyBindingProblem)
    case conflicts([KeyBindingConflict])
    /// Swapping needs exactly one conflict, and the previous binding has to
    /// be valid (and free) for the other command.
    case cannotSwap
}

/// The one source of truth for what every command is bound to: defaults,
/// the user's overrides on top, and the rules for changing them.
///
/// A value type with no I/O; `KeyBindingStore` persists it and publishes
/// changes to the UI.
public struct KeyBindingResolver: Sendable, Equatable {
    public enum Override: Hashable, Sendable {
        case bound(KeyBinding)
        case unbound
        var binding: KeyBinding? { if case .bound(let b) = self { b } else { nil } }
    }

    public let definitions: [KeyBindingDefinition]
    private let index: [String: Int]
    public private(set) var overrides: [KeyBindingRef: Override] = [:]

    public init(definitions: [KeyBindingDefinition]) {
        self.definitions = definitions
        var index: [String: Int] = [:]
        for (i, d) in definitions.enumerated() where index[d.id] == nil { index[d.id] = i }
        self.index = index
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.definitions == b.definitions && a.overrides == b.overrides
    }

    public func definition(_ id: String) -> KeyBindingDefinition? {
        index[id].map { definitions[$0] }
    }

    private var allRefs: [KeyBindingRef] {
        definitions.flatMap { d in KeyBindingSlot.allCases.map { KeyBindingRef(d.id, $0) } }
    }

    // MARK: - Reading

    public func defaultBinding(_ ref: KeyBindingRef) -> KeyBinding? {
        definition(ref.commandID)?.binding(ref.slot)
    }

    /// The effective binding: the override if there is one, else the default.
    public func binding(_ ref: KeyBindingRef) -> KeyBinding? {
        if let o = overrides[ref] { return o.binding }
        return defaultBinding(ref)
    }

    public func binding(_ id: String, _ slot: KeyBindingSlot) -> KeyBinding? {
        binding(KeyBindingRef(id, slot))
    }

    /// What to show next to a command in the palette, hints and the
    /// shortcuts sheet: its key if it has one, else its menu shortcut.
    public func displayBinding(_ id: String) -> KeyBinding? {
        binding(id, .key) ?? binding(id, .menu)
    }

    public func isOverridden(_ ref: KeyBindingRef) -> Bool { overrides[ref] != nil }

    public func isOverridden(_ id: String) -> Bool {
        KeyBindingSlot.allCases.contains { isOverridden(KeyBindingRef(id, $0)) }
    }

    public var hasOverrides: Bool { !overrides.isEmpty }

    // MARK: - Validation

    /// System and standard-app shortcuts a command may never take.
    public static let reserved: [KeyStroke: String] = {
        var r: [KeyStroke: String] = [:]
        func add(_ s: String, _ what: String) { r[KeyStroke(serialized: s)!] = what }
        add("cmd+q", "Quit")
        add("shift+cmd+q", "Log Out")
        add("opt+cmd+esc", "Force Quit")
        add("ctrl+cmd+q", "Lock Screen")
        add("cmd+w", "Close Window")
        add("cmd+h", "Hide")
        add("opt+cmd+h", "Hide Others")
        add("cmd+m", "Minimize")
        add("cmd+,", "Settings")
        add("cmd+tab", "switching apps")
        add("cmd+`", "switching windows")
        add("cmd+space", "Spotlight")
        add("ctrl+space", "switching input sources")
        add("ctrl+cmd+space", "Emoji & Symbols")
        add("ctrl+cmd+f", "Full Screen")
        add("cmd+c", "Copy")
        add("cmd+v", "Paste")
        add("cmd+x", "Cut")
        add("cmd+a", "Select All")
        add("cmd+z", "Undo")
        add("shift+cmd+z", "Redo")
        add("cmd+#", "screenshots")
        add("cmd+$", "screenshots")
        add("cmd+%", "screenshots")
        add("opt+cmd+d", "showing the Dock")
        return r
    }()

    /// Whether `binding` could ever go in `ref`'s slot, ignoring other commands.
    public func problem(with binding: KeyBinding, for ref: KeyBindingRef) -> KeyBindingProblem? {
        guard definition(ref.commandID) != nil else { return .unknownCommand }
        guard let first = binding.first else { return .empty }
        if let what = binding.strokes.lazy.compactMap({ Self.reserved[$0] }).first { return .reserved(what) }
        switch ref.slot {
        case .menu:
            if binding.isSequence { return .tooLong }
            if first.modifiers.isDisjoint(with: [.command, .control]) { return .menuNeedsCommandOrControl }
        case .key:
            if binding.strokes.count > 2 { return .tooLong }
            if binding.isSequence && binding.strokes.contains(where: \.isChord) { return .sequenceNeedsPlainKeys }
        }
        return nil
    }

    /// Other commands whose effective binding collides with `binding` in
    /// `ref`'s slot.
    ///
    /// Menu shortcuts work everywhere, so they collide with any equal binding.
    /// Keys collide when their scopes can be active together.
    public func conflicts(for binding: KeyBinding, at ref: KeyBindingRef) -> [KeyBindingConflict] {
        guard let mine = definition(ref.commandID) else { return [] }
        var result: [KeyBindingConflict] = []
        for other in allRefs where other.commandID != ref.commandID {
            guard let theirs = self.binding(other), let otherDef = definition(other.commandID) else { continue }
            let global = ref.slot == .menu || other.slot == .menu
            guard global || mine.scope.overlaps(otherDef.scope) else { continue }
            if theirs == binding {
                result.append(KeyBindingConflict(ref: other, binding: theirs, kind: .same))
            } else if ref.slot == .key && other.slot == .key && Self.prefixClash(theirs, binding) {
                result.append(KeyBindingConflict(ref: other, binding: theirs, kind: .prefix))
            }
        }
        return result
    }

    /// One is a single stroke and the other is a sequence starting with it.
    private static func prefixClash(_ a: KeyBinding, _ b: KeyBinding) -> Bool {
        guard a.isSequence != b.isSequence else { return false }
        let (single, sequence) = a.isSequence ? (b, a) : (a, b)
        return single.first == sequence.first
    }

    /// Everything that would stop `binding` going straight into `ref`.
    /// `nil` asks about unbinding, which always works.
    public func check(_ binding: KeyBinding?, for ref: KeyBindingRef) -> KeyBindingCheck {
        guard definition(ref.commandID) != nil else { return .problem(.unknownCommand) }
        guard let binding else { return self.binding(ref) == nil ? .unchanged : .ok }
        if self.binding(ref) == binding { return .unchanged }
        if let p = problem(with: binding, for: ref) { return .problem(p) }
        let c = conflicts(for: binding, at: ref)
        return c.isEmpty ? .ok : .conflicts(c)
    }

    /// Whether `.swap` would succeed for this assignment.
    public func canSwap(_ binding: KeyBinding, into ref: KeyBindingRef) -> Bool {
        var copy = self
        return (try? copy.assign(binding, to: ref, resolving: .swap)) != nil
    }

    // MARK: - Changing

    /// Binds `ref` to `binding` (nil unbinds). Conflicts throw unless a
    /// resolution says what to do with the other command.
    public mutating func assign(_ binding: KeyBinding?, to ref: KeyBindingRef,
                                resolving resolution: KeyBindingResolution? = nil) throws(KeyBindingAssignmentError) {
        guard definition(ref.commandID) != nil else { throw .problem(.unknownCommand) }
        guard let binding else {
            set(nil, at: ref)
            return
        }
        if self.binding(ref) == binding { return }
        if let p = problem(with: binding, for: ref) { throw .problem(p) }
        let conflicts = conflicts(for: binding, at: ref)
        guard !conflicts.isEmpty else {
            set(binding, at: ref)
            return
        }
        switch resolution {
        case nil:
            throw .conflicts(conflicts)
        case .replace:
            for c in conflicts { set(nil, at: c.ref) }
            set(binding, at: ref)
        case .swap:
            guard conflicts.count == 1, let other = conflicts.first?.ref else { throw .cannotSwap }
            let previous = self.binding(ref)
            var next = self
            next.set(binding, at: ref)
            if let previous {
                if next.problem(with: previous, for: other) != nil { throw .cannotSwap }
                if !next.conflicts(for: previous, at: other).filter({ $0.ref != ref }).isEmpty { throw .cannotSwap }
            }
            next.set(previous, at: other)
            // The swap must leave this command's new binding conflict-free.
            guard next.conflicts(for: binding, at: ref).isEmpty else { throw .cannotSwap }
            self = next
        }
    }

    /// Records an override, or clears it when it equals the default.
    private mutating func set(_ binding: KeyBinding?, at ref: KeyBindingRef) {
        if binding == defaultBinding(ref) {
            overrides[ref] = nil
        } else {
            overrides[ref] = binding.map(Override.bound) ?? .unbound
        }
    }

    /// Restores one slot's default. If another command has since taken that
    /// key, the other command's slot is reset too, so the result stays
    /// conflict-free (defaults never collide with each other).
    public mutating func reset(_ ref: KeyBindingRef) {
        overrides[ref] = nil
        guard let b = binding(ref) else { return }
        for c in conflicts(for: b, at: ref) where isOverridden(c.ref) { reset(c.ref) }
    }

    /// Restores both slots of a command (see `reset(_:)`).
    public mutating func reset(command id: String) {
        for slot in KeyBindingSlot.allCases { reset(KeyBindingRef(id, slot)) }
    }

    public mutating func resetAll() { overrides.removeAll() }

    // MARK: - Lookup (key router)

    /// Key bindings in effect, with alternates that nothing else claims.
    private var activeKeyBindings: [(id: String, scope: KeyBindingScope, binding: KeyBinding, primary: Bool)] {
        var primary: [(String, KeyBindingScope, KeyBinding, Bool)] = []
        for d in definitions {
            if let b = binding(d.id, .key) { primary.append((d.id, d.scope, b, true)) }
        }
        var result = primary
        for d in definitions where !isOverridden(KeyBindingRef(d.id, .key)) {
            for alt in d.alternates {
                let ref = KeyBindingRef(d.id, .key)
                if conflicts(for: alt, at: ref).isEmpty { result.append((d.id, d.scope, alt, false)) }
            }
        }
        return result
    }

    /// The command a typed key (or completed sequence) runs, given which
    /// scopes are active. The narrowest matching scope wins; primary keys
    /// beat alternates.
    public func command(forKey binding: KeyBinding, activeScopes: Set<KeyBindingScope>) -> String? {
        activeKeyBindings
            .filter { $0.binding == binding && activeScopes.contains($0.scope) }
            .max { a, b in
                a.scope.specificity != b.scope.specificity ? a.scope.specificity < b.scope.specificity : (!a.primary && b.primary)
            }?.id
    }

    /// The command whose menu shortcut is `binding`, if any.
    public func command(forMenu binding: KeyBinding) -> String? {
        definitions.first { self.binding($0.id, .menu) == binding }?.id
    }

    /// Whether `stroke` starts a sequence, so the router should wait for a second key.
    public func isPrefix(_ stroke: KeyStroke, activeScopes: Set<KeyBindingScope>) -> Bool {
        activeKeyBindings.contains { $0.binding.isSequence && $0.binding.first == stroke && activeScopes.contains($0.scope) }
    }

    /// Second keys available after `prefix`, in table order, for the hint bar.
    public func continuations(after prefix: KeyStroke) -> [(commandID: String, stroke: KeyStroke)] {
        var seen = Set<KeyStroke>()
        var out: [(String, KeyStroke)] = []
        for entry in activeKeyBindings where entry.binding.isSequence && entry.binding.first == prefix {
            let second = entry.binding.strokes[1]
            if entry.primary || !seen.contains(second) {
                if seen.insert(second).inserted { out.append((entry.id, second)) }
            }
        }
        return out
    }

    // MARK: - Persistence

    private struct Stored: Codable {
        var version = 1
        /// `archive.key` → `y`; an empty string means deliberately unbound.
        var overrides: [String: String]
    }

    public func encodedOverrides() throws -> Data {
        var map: [String: String] = [:]
        for (ref, o) in overrides { map[ref.description] = o.binding?.serialized ?? "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Stored(overrides: map))
    }

    /// Applies saved overrides. Entries for unknown commands, unparsable keys,
    /// or bindings that are no longer allowed are dropped, and anything that
    /// would collide with what's already loaded is skipped.
    public mutating func loadOverrides(from data: Data) {
        guard let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return }
        overrides.removeAll()
        for (key, value) in stored.overrides.sorted(by: { $0.key < $1.key }) {
            guard let ref = KeyBindingRef(stored: key), definition(ref.commandID) != nil else { continue }
            if value.isEmpty {
                set(nil, at: ref)
            } else if let b = KeyBinding(serialized: value) {
                try? assign(b, to: ref, resolving: .replace)
            }
        }
    }
}
