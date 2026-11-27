import CentralCore
import Foundation

public struct KeyModifiers: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let control = KeyModifiers(rawValue: 1 << 0)
    public static let option = KeyModifiers(rawValue: 1 << 1)
    public static let shift = KeyModifiers(rawValue: 1 << 2)
    public static let command = KeyModifiers(rawValue: 1 << 3)
}

public enum KeyBindingParseError: Error, Sendable, Hashable {
    case empty
    case missingKey(String)
    case unknownModifier(String)
}

/// One key press: a key plus modifiers, e.g. ⌘K or ⇧I.
///
/// Keys are normalized: letters lowercase, named keys spelled canonically
/// (`return`, `escape`, `tab`, `space`, `delete`, `forwardDelete`, `up`, `down`, `left`,
/// `right`, `home`, `end`, `pageUp`, `pageDown`, `f1`…`f20`). Punctuation is literal.
public struct KeyChord: Hashable, Sendable, CustomStringConvertible {
    public var key: String
    public var modifiers: KeyModifiers

    public init(key: String, modifiers: KeyModifiers = []) {
        self.key = Self.normalize(key: key)
        self.modifiers = modifiers
    }

    /// Parses `"cmd+shift+k"`, `"⌘K"`-free ASCII spellings, `"shift+3"`, `"#"`, `"cmd+plus"`.
    public init(parsing text: String) throws(KeyBindingParseError) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw .empty }
        // A lone "+" (or a trailing "++") is the plus key.
        var parts = trimmed.split(separator: "+", omittingEmptySubsequences: true).map(String.init)
        if trimmed.hasSuffix("+") { parts.append("plus") }
        guard let keyPart = parts.popLast() else { throw .missingKey(text) }
        var modifiers: KeyModifiers = []
        for part in parts {
            switch part.lowercased() {
            case "cmd", "command", "⌘", "meta", "super": modifiers.insert(.command)
            case "shift", "⇧": modifiers.insert(.shift)
            case "opt", "option", "alt", "⌥": modifiers.insert(.option)
            case "ctrl", "control", "⌃": modifiers.insert(.control)
            default: throw .unknownModifier(part)
            }
        }
        self.init(key: keyPart, modifiers: modifiers)
    }

    static func normalize(key: String) -> String {
        let lower = key.lowercased()
        switch lower {
        case "enter", "return", "↩", "⏎": return "return"
        case "esc", "escape", "⎋": return "escape"
        case "tab", "⇥": return "tab"
        case "space", "spacebar", " ": return "space"
        case "backspace", "delete", "del", "⌫": return "delete"
        case "forwarddelete", "⌦": return "forwardDelete"
        case "up", "arrowup", "↑": return "up"
        case "down", "arrowdown", "↓": return "down"
        case "left", "arrowleft", "←": return "left"
        case "right", "arrowright", "→": return "right"
        case "pageup": return "pageUp"
        case "pagedown": return "pageDown"
        case "plus": return "+"
        case "comma": return ","
        case "slash": return "/"
        default: return lower
        }
    }

    /// Canonical, parseable spelling: modifiers in ⌃⌥⇧⌘ order, e.g. `"shift+cmd+k"`.
    public var description: String {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("ctrl") }
        if modifiers.contains(.option) { parts.append("opt") }
        if modifiers.contains(.shift) { parts.append("shift") }
        if modifiers.contains(.command) { parts.append("cmd") }
        parts.append(key == "+" ? "plus" : key)
        return parts.joined(separator: "+")
    }

    /// Mac menu-style glyphs, e.g. `"⇧⌘K"`.
    public var displayString: String {
        var result = ""
        if modifiers.contains(.control) { result += "⌃" }
        if modifiers.contains(.option) { result += "⌥" }
        if modifiers.contains(.shift) { result += "⇧" }
        if modifiers.contains(.command) { result += "⌘" }
        let glyphs: [String: String] = [
            "return": "↩", "escape": "⎋", "tab": "⇥", "space": "Space", "delete": "⌫",
            "forwardDelete": "⌦", "up": "↑", "down": "↓", "left": "←", "right": "→",
            "home": "↖", "end": "↘", "pageUp": "⇞", "pageDown": "⇟",
        ]
        result += glyphs[key] ?? key.uppercased()
        return result
    }
}

/// A shortcut: one chord (`⌘K`) or a sequence (`g` then `i`).
/// Encodes as its canonical string, e.g. `"cmd+k"` or `"g i"`.
public struct KeyBinding: Hashable, Sendable, Codable, CustomStringConvertible, ExpressibleByStringLiteral {
    public var chords: [KeyChord]

    public init(_ chords: [KeyChord]) {
        precondition(!chords.isEmpty, "A key binding needs at least one chord")
        self.chords = chords
    }

    public init(_ chord: KeyChord) { self.init([chord]) }

    /// Space-separated chords: `"g i"`, `"cmd+shift+k"`, `"space"` (a single space key).
    public init(parsing text: String) throws(KeyBindingParseError) {
        let tokens = text.split(separator: " ", omittingEmptySubsequences: true)
        if tokens.isEmpty {
            if text.contains(" ") { self.init(KeyChord(key: "space")); return }
            throw .empty
        }
        var chords: [KeyChord] = []
        for token in tokens { chords.append(try KeyChord(parsing: String(token))) }
        self.init(chords)
    }

    /// For literals in code. Crashes on malformed literals (a programmer error).
    public init(stringLiteral value: String) {
        do {
            try self.init(parsing: value)
        } catch {
            preconditionFailure("Invalid key binding literal '\(value)': \(error)")
        }
    }

    public var description: String { chords.map(\.description).joined(separator: " ") }

    /// `"⌘K"`, or `"G then I"` style for sequences (`"G I"`).
    public var displayString: String { chords.map(\.displayString).joined(separator: " ") }

    public var isSequence: Bool { chords.count > 1 }

    /// Whether `prefix` is a strict prefix of this binding (for chord-sequence matching).
    public func hasPrefix(_ prefix: [KeyChord]) -> Bool {
        prefix.count < chords.count && Array(chords.prefix(prefix.count)) == prefix
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        do {
            try self.init(parsing: text)
        } catch {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Invalid key binding '\(text)': \(error)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
