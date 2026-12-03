import Foundation

/// Who handles a key-down in the main window.
public enum KeyRoute: Equatable, Sendable {
    /// The focused text field or editor (typing, native ⌘Z, ⌘A …).
    case textField
    /// The app's command table (single keys, sequences, chords).
    case app
}

/// The rules the window's key router follows, kept free of AppKit so they can be tested.
public enum KeyRoutePolicy {
    /// Commands whose chord works even while a text field has focus.
    public static let availableWhileTyping: Set<String> = ["palette"]

    /// Where `stroke` goes. With a text field focused only an always-available command's
    /// modifier chord (⌘K) reaches the app; single keys, sequences and everything else
    /// stay with the field, so typing "f" in search never forwards a message.
    /// - Parameter command: the command the stroke is bound to as a menu or key shortcut, if any.
    public static func route(_ stroke: KeyStroke, command: String?, textFocused: Bool) -> KeyRoute {
        guard textFocused else { return .app }
        if let command, stroke.isChord, availableWhileTyping.contains(command) { return .app }
        return .textField
    }

    /// Edit ▸ Undo (⌘Z): the text field's own undo while editing, the app's Undo
    /// (the same as `z`) otherwise.
    public static func undoRoute(textFocused: Bool) -> KeyRoute {
        textFocused ? .textField : .app
    }
}
