import AppKit
import CentralDesign
import CentralMail
import SwiftUI

/// App-side views of `KeyBindingStore`: the command table's bindings as
/// keycap tokens, menu key equivalents, and key events as strokes.
extension KeyBindingStore {
    func binding(_ command: Command, _ slot: KeyBindingSlot) -> KeyBinding? {
        binding(command.bindingID, slot)
    }

    /// What the palette, hint bar, tooltips and the shortcuts sheet show.
    func display(_ command: Command) -> KeyBinding? { displayBinding(command.bindingID) }

    /// Keycap tokens for `KeyCombo`/`IconButton`; empty when unbound.
    func tokens(_ command: Command) -> [String] { display(command)?.tokens ?? [] }

    func style(_ command: Command) -> KeyCombo.Style { display(command)?.comboStyle ?? .chord }

    /// The menu bar key equivalent.
    func menuShortcut(_ command: Command) -> KeyboardShortcut? {
        binding(command, .menu)?.keyboardShortcut
    }
}

extension KeyBinding {
    var comboStyle: KeyCombo.Style { isSequence ? .sequence : .chord }

    /// A menu key equivalent; only single strokes have one.
    var keyboardShortcut: KeyboardShortcut? {
        guard strokes.count == 1, let stroke = first, let key = stroke.keyEquivalent else { return nil }
        return KeyboardShortcut(key, modifiers: stroke.eventModifiers)
    }
}

extension KeyStroke {
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mods: KeyModifiers = []
        if flags.contains(.command) { mods.insert(.command) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.option) { mods.insert(.option) }
        if flags.contains(.shift) { mods.insert(.shift) }
        self.init(keyCode: event.keyCode, charactersIgnoringModifiers: event.charactersIgnoringModifiers, modifiers: mods)
    }

    var eventModifiers: EventModifiers {
        var m: EventModifiers = []
        if modifiers.contains(.command) { m.insert(.command) }
        if modifiers.contains(.control) { m.insert(.control) }
        if modifiers.contains(.option) { m.insert(.option) }
        if modifiers.contains(.shift) { m.insert(.shift) }
        return m
    }

    var keyEquivalent: KeyEquivalent? {
        switch key {
        case "return": .return
        case "esc": .escape
        case "tab": .tab
        case "delete": .delete
        case "forwarddelete": .deleteForward
        case "space": .space
        case "up": .upArrow
        case "down": .downArrow
        case "left": .leftArrow
        case "right": .rightArrow
        case "home": .home
        case "end": .end
        case "pageup": .pageUp
        case "pagedown": .pageDown
        default: key.count == 1 ? KeyEquivalent(Character(key)) : nil
        }
    }
}

extension AppModel {
    /// Scopes whose key bindings can fire right now.
    var activeShortcutScopes: Set<KeyBindingScope> {
        var scopes: Set<KeyBindingScope> = [.mailbox]
        if !bulk.isEmpty { scopes.insert(.selection) }
        if focusMode { scopes.insert(.focusedReading) }
        return scopes
    }
}
