import Foundation

/// Modifier keys, independent of AppKit so the binding logic can be unit tested.
public struct KeyModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let control = KeyModifiers(rawValue: 1 << 0)
    public static let option = KeyModifiers(rawValue: 1 << 1)
    public static let shift = KeyModifiers(rawValue: 1 << 2)
    public static let command = KeyModifiers(rawValue: 1 << 3)

    /// Modifiers that turn a key into a chord rather than typed text.
    public static let chordMask: KeyModifiers = [.control, .option, .command]

    /// Mac display order: ⌃ ⌥ ⇧ ⌘.
    static let ordered: [(KeyModifiers, token: String, serialized: String)] = [
        (.control, "ctrl", "ctrl"), (.option, "opt", "opt"), (.shift, "shift", "shift"), (.command, "cmd", "cmd"),
    ]
}

/// One key press: a key plus modifiers, normalised so the same physical press
/// always produces the same value.
///
/// - Letters are stored lowercase; an uppercase letter means Shift.
/// - Other printable characters keep the character the keyboard produced
///   (`#`, `?`, `!`), and Shift is dropped because the character already
///   implies it. That matches what `charactersIgnoringModifiers` reports.
/// - Non-printing keys use names: `return`, `esc`, `tab`, `delete`, `space`,
///   `up`, `down`, `left`, `right`, `forwarddelete`, `home`, `end`,
///   `pageup`, `pagedown`, `f1`…`f12`. They keep Shift (`shift+tab`).
public struct KeyStroke: Hashable, Sendable, CustomStringConvertible {
    public let key: String
    public let modifiers: KeyModifiers

    public static let namedKeys: Set<String> = [
        "return", "esc", "tab", "delete", "space", "up", "down", "left", "right",
        "forwarddelete", "home", "end", "pageup", "pagedown",
        "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12",
    ]

    private static let aliases: [String: String] = [
        "enter": "return", "escape": "esc", "backspace": "delete", "del": "forwarddelete",
    ]

    public init(_ key: String, _ modifiers: KeyModifiers = []) {
        var mods = modifiers
        var k = key
        let lowered = key.lowercased()
        if key.count > 1 {
            k = Self.aliases[lowered] ?? lowered
        } else if let ch = key.first, ch.isLetter {
            if ch.isUppercase { mods.insert(.shift) }
            k = lowered
        } else if key != " " {
            // `#`, `?`, `1`: the character already encodes Shift.
            mods.remove(.shift)
        } else {
            k = "space"
        }
        self.key = k
        self.modifiers = mods
    }

    /// Builds a stroke from a key event's raw parts. Returns nil for keys that
    /// can't be bound (modifier-only presses, dead keys).
    public init?(keyCode: UInt16, charactersIgnoringModifiers chars: String?, modifiers: KeyModifiers) {
        if let name = Self.keyCodeNames[keyCode] {
            self.init(name, modifiers)
            return
        }
        guard let chars, chars.count == 1, let ch = chars.first,
              !ch.isWhitespace, !(ch.unicodeScalars.first.map { CharacterSet.controlCharacters.contains($0) } ?? true)
        else { return nil }
        self.init(String(ch), modifiers)
    }

    static let keyCodeNames: [UInt16: String] = [
        36: "return", 76: "return", 53: "esc", 48: "tab", 51: "delete", 117: "forwarddelete", 49: "space",
        123: "left", 124: "right", 125: "down", 126: "up", 115: "home", 119: "end", 116: "pageup", 121: "pagedown",
        122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6", 98: "f7", 100: "f8", 101: "f9",
        109: "f10", 103: "f11", 111: "f12",
    ]

    /// Has ⌘, ⌃ or ⌥: never typed as text.
    public var isChord: Bool { !modifiers.isDisjoint(with: .chordMask) }

    public var isNamedKey: Bool { Self.namedKeys.contains(key) }

    /// Tokens for the design system's `KeyCombo`, modifiers first.
    public var tokens: [String] {
        KeyModifiers.ordered.filter { modifiers.contains($0.0) }.map(\.token) + [displayKey]
    }

    /// Key token as `Keycap` should draw it (it already knows the common names).
    var displayKey: String {
        switch key {
        case "forwarddelete": "⌦"
        case "home": "↖"
        case "end": "↘"
        case "pageup": "⇞"
        case "pagedown": "⇟"
        default: key.hasPrefix("f") && key.count > 1 && Int(key.dropFirst()) != nil ? key.uppercased() : key
        }
    }

    /// `ctrl+cmd+a`, `?`, `shift+tab`: the persisted form.
    public var serialized: String {
        (KeyModifiers.ordered.filter { modifiers.contains($0.0) }.map(\.serialized) + [key]).joined(separator: "+")
    }

    public init?(serialized: String) {
        var rest = Substring(serialized)
        var mods: KeyModifiers = []
        var matched = true
        while matched {
            matched = false
            for (mod, _, name) in KeyModifiers.ordered where rest.hasPrefix(name + "+") && rest.count > name.count + 1 {
                mods.insert(mod)
                rest = rest.dropFirst(name.count + 1)
                matched = true
            }
        }
        guard !rest.isEmpty, rest.count == 1 || Self.namedKeys.contains(String(rest).lowercased()) || Self.aliases[String(rest).lowercased()] != nil
        else { return nil }
        self.init(String(rest), mods)
    }

    /// Human-readable, for messages: `⌃⌘A`, `G`, `⇧⇥`.
    public var description: String {
        let glyphs: [(KeyModifiers, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        let mods = glyphs.filter { modifiers.contains($0.0) }.map(\.1).joined()
        let k: String = switch key {
        case "return": "↩"
        case "esc": "Esc"
        case "tab": "⇥"
        case "delete": "⌫"
        case "space": "Space"
        case "up": "↑"
        case "down": "↓"
        case "left": "←"
        case "right": "→"
        default: displayKey.count == 1 ? displayKey.uppercased() : displayKey
        }
        return mods + k
    }
}

/// What a command is bound to: one stroke (`e`, `⌘K`) or a two-key sequence
/// (`g` then `i`).
public struct KeyBinding: Hashable, Sendable, CustomStringConvertible, Codable {
    public let strokes: [KeyStroke]

    public init(_ strokes: [KeyStroke]) { self.strokes = strokes }
    public init(_ stroke: KeyStroke) { self.strokes = [stroke] }

    /// Parses the persisted form: strokes separated by spaces (`g i`,
    /// `ctrl+cmd+a`). Returns nil for anything malformed.
    public init?(serialized: String) {
        let parts = serialized.split(separator: " ", omittingEmptySubsequences: true)
        let strokes = parts.compactMap { KeyStroke(serialized: String($0)) }
        guard !strokes.isEmpty, strokes.count == parts.count else { return nil }
        self.strokes = strokes
    }

    public var serialized: String { strokes.map(\.serialized).joined(separator: " ") }

    public var isSequence: Bool { strokes.count > 1 }
    public var first: KeyStroke? { strokes.first }

    /// Tokens for `KeyCombo`: a chord's modifiers and key, or a sequence's keys.
    public var tokens: [String] { strokes.flatMap(\.tokens) }

    public var description: String { strokes.map(\.description).joined(separator: " then ") }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let value = KeyBinding(serialized: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Bad key binding \(raw)"))
        }
        self = value
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(serialized)
    }
}

extension KeyBinding: ExpressibleByStringLiteral {
    /// Literal bindings are for the defaults table and tests; they must parse.
    public init(stringLiteral value: String) {
        guard let parsed = KeyBinding(serialized: value) else { preconditionFailure("Bad key binding literal \(value)") }
        self = parsed
    }
}
