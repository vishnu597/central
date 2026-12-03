import Foundation
import Testing
@testable import CentralMail

@Suite struct KeyRoutePolicyTests {
    @Test func singleKeysAndSequencesNeverFireWhileTyping() {
        // Observed: after relaunch the search field had focus and "f" opened a Forward composer.
        for (stroke, command) in [(KeyStroke("f"), "forward"), (KeyStroke("j"), "next"), (KeyStroke("g"), nil),
                                  (KeyStroke("e"), "archive"), (KeyStroke("z"), "undo"), (KeyStroke("#"), "trash")] {
            #expect(KeyRoutePolicy.route(stroke, command: command, textFocused: true) == .textField)
            #expect(KeyRoutePolicy.route(stroke, command: command, textFocused: false) == .app)
        }
    }

    @Test func paletteChordWorksFromTheSearchField() {
        #expect(KeyRoutePolicy.route(KeyStroke("k", .command), command: "palette", textFocused: true) == .app)
        // Other chords (⌘A, ⌘C, a customised ⌘E archive) stay with the field.
        #expect(KeyRoutePolicy.route(KeyStroke("a", .command), command: "selectAll", textFocused: true) == .textField)
        #expect(KeyRoutePolicy.route(KeyStroke("e", .command), command: "archive", textFocused: true) == .textField)
        #expect(KeyRoutePolicy.route(KeyStroke("c", .command), command: nil, textFocused: true) == .textField)
        // A palette bound to a bare key still types into the field.
        #expect(KeyRoutePolicy.route(KeyStroke("p"), command: "palette", textFocused: true) == .textField)
    }

    @Test func defaultPaletteBindingIsReachableWhileTyping() {
        let resolver = KeyBindingResolver(definitions: DefaultKeyBindings.all)
        let id = resolver.command(forMenu: KeyBinding("cmd+k"))
        #expect(id == "palette")
        #expect(KeyRoutePolicy.route(KeyStroke("k", .command), command: id, textFocused: true) == .app)
    }

    @Test func commandZUndoesTheAppUnlessEditingText() {
        #expect(KeyRoutePolicy.undoRoute(textFocused: false) == .app)
        #expect(KeyRoutePolicy.undoRoute(textFocused: true) == .textField)
    }
}
