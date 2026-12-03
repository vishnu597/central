import Foundation
import Testing
@testable import CentralMail

@Suite struct KeyStrokeTests {
    @Test func normalisesLettersSymbolsAndNamedKeys() {
        #expect(KeyStroke("E") == KeyStroke("e", .shift))
        #expect(KeyStroke("#", .shift) == KeyStroke("#"))
        #expect(KeyStroke("Enter").key == "return")
        #expect(KeyStroke("tab", .shift).modifiers == .shift)
        #expect(KeyStroke("k", .command).isChord)
        #expect(!KeyStroke("k", .shift).isChord)
    }

    @Test func fromEventParts() {
        // ⇧I reports "I"; ⇧3 reports "#"; Return is identified by key code.
        #expect(KeyStroke(keyCode: 34, charactersIgnoringModifiers: "I", modifiers: .shift) == KeyStroke("i", .shift))
        #expect(KeyStroke(keyCode: 20, charactersIgnoringModifiers: "#", modifiers: .shift) == KeyStroke("#"))
        #expect(KeyStroke(keyCode: 36, charactersIgnoringModifiers: "\r", modifiers: [.command, .option])
            == KeyStroke("return", [.command, .option]))
        #expect(KeyStroke(keyCode: 0, charactersIgnoringModifiers: "", modifiers: []) == nil)
    }

    @Test func serialisationRoundTrips() throws {
        for raw in ["e", "I", "ctrl+cmd+a", "shift+tab", "cmd+?", "g i", "* a", "opt+cmd+return", "cmd++", "cmd+delete"] {
            let b = try #require(KeyBinding(serialized: raw), "\(raw)")
            #expect(KeyBinding(serialized: b.serialized) == b)
        }
        #expect(KeyBinding(serialized: "") == nil)
        #expect(KeyBinding(serialized: "cmd+bogus") == nil)
        #expect(KeyBinding("ctrl+cmd+a").serialized == "ctrl+cmd+a")
        #expect(KeyBinding("I").serialized == "shift+i")
    }

    @Test func displayTokensAndDescription() {
        #expect(KeyBinding("ctrl+cmd+s").tokens == ["ctrl", "cmd", "s"])
        #expect(KeyBinding("g i").tokens == ["g", "i"])
        #expect(KeyBinding("I").tokens == ["shift", "i"])
        #expect(KeyBinding("ctrl+cmd+a").description == "⌃⌘A")
        #expect(KeyBinding("g i").description == "G then I")
    }
}

@Suite struct KeyBindingResolverTests {
    private func resolver() -> KeyBindingResolver { KeyBindingResolver(definitions: DefaultKeyBindings.all) }
    private let all: Set<KeyBindingScope> = Set(KeyBindingScope.allCases)

    // MARK: Defaults

    @Test func defaultsAreValidUniqueAndConflictFree() {
        let r = resolver()
        #expect(Set(DefaultKeyBindings.all.map(\.id)).count == DefaultKeyBindings.all.count)
        for d in DefaultKeyBindings.all {
            for slot in KeyBindingSlot.allCases {
                let ref = KeyBindingRef(d.id, slot)
                guard let b = r.binding(ref) else { continue }
                #expect(r.problem(with: b, for: ref) == nil, "\(ref) \(b)")
                #expect(r.conflicts(for: b, at: ref).isEmpty, "\(ref) \(b)")
            }
        }
    }

    @Test func defaultBindings() {
        let r = resolver()
        #expect(r.binding("archive", .key) == "e")
        #expect(r.binding("archive", .menu) == "ctrl+cmd+a")
        #expect(r.binding("goInbox", .key) == "g i")
        #expect(r.binding("palette", .key) == nil)
        #expect(r.displayBinding("palette") == "cmd+k")
        #expect(r.displayBinding("devDeliverMail") == nil)
        #expect(!r.hasOverrides)
    }

    @Test func lookupUsesScopesAndAlternates() {
        let r = resolver()
        #expect(r.command(forKey: "e", activeScopes: all) == "archive")
        #expect(r.command(forKey: "y", activeScopes: all) == "archive")
        #expect(r.command(forKey: "g i", activeScopes: all) == "goInbox")
        #expect(r.command(forKey: "esc", activeScopes: [.mailbox, .selection]) == "clearSelection")
        #expect(r.command(forKey: "esc", activeScopes: [.mailbox, .focusedReading]) == "back")
        #expect(r.command(forKey: "esc", activeScopes: [.mailbox]) == nil)
        #expect(r.isPrefix(KeyStroke("g"), activeScopes: all))
        #expect(!r.isPrefix(KeyStroke("e"), activeScopes: all))
        #expect(r.command(forMenu: "cmd+k") == "palette")
        let afterG = r.continuations(after: KeyStroke("g")).map(\.commandID)
        #expect(afterG == ["goInbox", "goStarred", "goSent", "goDrafts", "goArchive", "goSnoozed", "goScheduled"])
        #expect(r.continuations(after: KeyStroke("*")).map(\.commandID) == ["selectAll", "clearSelection"])
    }

    // MARK: Overrides

    @Test func overrideChangesEffectiveBindingAndLookup() throws {
        var r = resolver()
        try r.assign("w", to: KeyBindingRef("archive", .key))
        #expect(r.binding("archive", .key) == "w")
        #expect(r.isOverridden(KeyBindingRef("archive", .key)))
        #expect(r.command(forKey: "w", activeScopes: all) == "archive")
        #expect(r.command(forKey: "e", activeScopes: all) == nil)
        // Customising the key retires the `y` alternate.
        #expect(r.command(forKey: "y", activeScopes: all) == nil)
    }

    @Test func assigningTheDefaultClearsTheOverride() throws {
        var r = resolver()
        let ref = KeyBindingRef("archive", .key)
        try r.assign("w", to: ref)
        try r.assign("e", to: ref)
        #expect(!r.isOverridden(ref))
        #expect(!r.hasOverrides)
    }

    @Test func unbinding() throws {
        var r = resolver()
        try r.assign(nil, to: KeyBindingRef("archive", .menu))
        #expect(r.binding("archive", .menu) == nil)
        #expect(r.isOverridden("archive"))
        #expect(r.check(nil, for: KeyBindingRef("archive", .menu)) == .unchanged)
    }

    @Test func sequencesAndPrefixes() throws {
        var r = resolver()
        try r.assign("g z", to: KeyBindingRef("undo", .key))
        #expect(r.command(forKey: "g z", activeScopes: all) == "undo")
        // `g` alone would make every `g …` sequence untypeable.
        let check = r.check("g", for: KeyBindingRef("compose", .key))
        guard case .conflicts(let c) = check else { Issue.record("expected conflicts, got \(check)"); return }
        #expect(c.allSatisfy { $0.kind == .prefix })
        #expect(c.contains { $0.ref.commandID == "goInbox" })
        // And a sequence starting with an existing single key collides with it.
        guard case .conflicts(let c2) = r.check("e x", for: KeyBindingRef("compose", .key)) else { Issue.record(); return }
        #expect(c2.map(\.ref) == [KeyBindingRef("archive", .key)])
    }

    // MARK: Validation

    @Test func reservedSystemShortcutsAreRejected() {
        let r = resolver()
        let ref = KeyBindingRef("compose", .menu)
        for raw in ["cmd+q", "cmd+w", "cmd+h", "cmd+,", "cmd+tab", "cmd+space", "cmd+c", "cmd+v", "cmd+z"] {
            guard case .problem(.reserved) = r.check(KeyBinding(serialized: raw)!, for: ref) else {
                Issue.record("\(raw) should be reserved"); continue
            }
        }
        // Also in the key slot.
        guard case .problem(.reserved(let what)) = r.check("cmd+q", for: KeyBindingRef("archive", .key)) else { Issue.record(); return }
        #expect(what == "Quit")
        var copy = r
        #expect(throws: KeyBindingAssignmentError.problem(.reserved("Quit"))) { try copy.assign("cmd+q", to: ref) }
        #expect(copy == r)
    }

    @Test func slotRules() {
        let r = resolver()
        #expect(r.check("e", for: KeyBindingRef("compose", .menu)) == .problem(.menuNeedsCommandOrControl))
        #expect(r.check("opt+e", for: KeyBindingRef("compose", .menu)) == .problem(.menuNeedsCommandOrControl))
        #expect(r.check("g cmd+i", for: KeyBindingRef("compose", .key)) == .problem(.sequenceNeedsPlainKeys))
        #expect(r.check("g h i", for: KeyBindingRef("compose", .key)) == .problem(.tooLong))
        #expect(r.check("g i", for: KeyBindingRef("compose", .menu)) == .problem(.tooLong))
        #expect(r.check("e", for: KeyBindingRef("nope", .key)) == .problem(.unknownCommand))
        #expect(r.check("e", for: KeyBindingRef("archive", .key)) == .unchanged)
        #expect(r.check("ctrl+cmd+x", for: KeyBindingRef("compose", .menu)) == .ok)
    }

    // MARK: Conflicts

    @Test func conflictDetection() {
        let r = resolver()
        guard case .conflicts(let c) = r.check("r", for: KeyBindingRef("archive", .key)) else { Issue.record(); return }
        #expect(c == [KeyBindingConflict(ref: KeyBindingRef("reply", .key), binding: "r", kind: .same)])
        // Menu shortcuts are global: they collide across slots.
        guard case .conflicts(let m) = r.check("cmd+k", for: KeyBindingRef("archive", .key)) else { Issue.record(); return }
        #expect(m.map(\.ref) == [KeyBindingRef("palette", .menu)])
    }

    @Test func scopesThatNeverOverlapMayShareKeys() throws {
        var r = resolver()
        // `back` (focused reading) and `clearSelection` (selection) already share esc.
        try r.assign("q", to: KeyBindingRef("back", .key))
        #expect(r.check("q", for: KeyBindingRef("clearSelection", .key)) == .ok)
        // A mailbox-wide command overlaps both.
        guard case .conflicts(let c) = r.check("q", for: KeyBindingRef("archive", .key)) else { Issue.record(); return }
        #expect(c.map(\.ref) == [KeyBindingRef("back", .key)])
    }

    @Test func conflictsThrowWithoutAResolution() {
        var r = resolver()
        #expect(throws: KeyBindingAssignmentError.self) { try r.assign("r", to: KeyBindingRef("archive", .key)) }
        #expect(r.binding("archive", .key) == "e")
    }

    @Test func replaceUnbindsTheOtherCommand() throws {
        var r = resolver()
        try r.assign("r", to: KeyBindingRef("archive", .key), resolving: .replace)
        #expect(r.binding("archive", .key) == "r")
        #expect(r.binding("reply", .key) == nil)
        #expect(r.command(forKey: "r", activeScopes: all) == "archive")
    }

    @Test func swapExchangesBindings() throws {
        var r = resolver()
        let ref = KeyBindingRef("archive", .key)
        #expect(r.canSwap("r", into: ref))
        try r.assign("r", to: ref, resolving: .swap)
        #expect(r.binding("archive", .key) == "r")
        #expect(r.binding("reply", .key) == "e")
        #expect(r.command(forKey: "e", activeScopes: all) == "reply")
    }

    @Test func swapRefusedWhenPreviousBindingDoesNotFit() {
        var r = resolver()
        // archive's old key `e` can't become palette's menu shortcut.
        let ref = KeyBindingRef("archive", .key)
        #expect(!r.canSwap("cmd+k", into: ref))
        #expect(throws: KeyBindingAssignmentError.cannotSwap) { try r.assign("cmd+k", to: ref, resolving: .swap) }
        #expect(r.binding("palette", .menu) == "cmd+k")
    }

    // MARK: Reset

    @Test func resetOneAndAll() throws {
        var r = resolver()
        try r.assign("w", to: KeyBindingRef("archive", .key))
        try r.assign("ctrl+cmd+x", to: KeyBindingRef("compose", .menu))
        r.reset(KeyBindingRef("archive", .key))
        #expect(r.binding("archive", .key) == "e")
        #expect(r.binding("compose", .menu) == "ctrl+cmd+x")
        r.resetAll()
        #expect(!r.hasOverrides)
        #expect(r.binding("compose", .menu) == "cmd+n")
    }

    @Test func resetResolvesCollisionWithAKeyTakenSince() throws {
        var r = resolver()
        try r.assign("w", to: KeyBindingRef("archive", .key))
        try r.assign("e", to: KeyBindingRef("reply", .key))
        // archive's default `e` is now reply's, so resetting archive resets reply too.
        r.reset(command: "archive")
        #expect(r.binding("archive", .key) == "e")
        #expect(r.binding("reply", .key) == "r")
        #expect(!r.hasOverrides)
    }

    // MARK: Persistence

    @Test func persistenceRoundTrip() throws {
        var r = resolver()
        try r.assign("r", to: KeyBindingRef("archive", .key), resolving: .swap)
        try r.assign(nil, to: KeyBindingRef("compose", .menu))
        try r.assign("ctrl+cmd+n", to: KeyBindingRef("compose", .menu))
        try r.assign(nil, to: KeyBindingRef("trash", .key))
        let data = try r.encodedOverrides()
        var loaded = resolver()
        loaded.loadOverrides(from: data)
        #expect(loaded == r)
        #expect(loaded.binding("trash", .key) == nil)
        #expect(loaded.binding("reply", .key) == "e")
    }

    @Test func loadingDropsUnknownAndInvalidEntries() {
        let json = #"{"version":1,"overrides":{"nope.key":"q","archive.key":"cmd+q","compose.key":"zz zz","reply.menu":"ctrl+cmd+r"}}"#
        var r = resolver()
        r.loadOverrides(from: Data(json.utf8))
        #expect(r.overrides.count == 1)
        #expect(r.binding("reply", .menu) == "ctrl+cmd+r")
        #expect(r.binding("archive", .key) == "e")
        // Garbage leaves the resolver untouched.
        var g = resolver()
        g.loadOverrides(from: Data("not json".utf8))
        #expect(!g.hasOverrides)
    }
}

@MainActor
@Suite struct KeyBindingStoreTests {
    private func freshDefaults() -> UserDefaults {
        let name = "central.tests.keybindings.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @Test func persistsAcrossInstances() throws {
        let defaults = freshDefaults()
        let a = KeyBindingStore(defaults: defaults)
        try a.assign("w", to: KeyBindingRef("archive", .key))
        #expect(defaults.data(forKey: KeyBindingStore.defaultsKey) != nil)
        let b = KeyBindingStore(defaults: defaults)
        #expect(b.binding("archive", .key) == "w")
        #expect(b.resolver == a.resolver)
    }

    @Test func resetAllClearsStorage() throws {
        let defaults = freshDefaults()
        let store = KeyBindingStore(defaults: defaults)
        try store.assign("w", to: KeyBindingRef("archive", .key))
        store.resetAll()
        #expect(defaults.data(forKey: KeyBindingStore.defaultsKey) == nil)
        #expect(KeyBindingStore(defaults: defaults).binding("archive", .key) == "e")
    }

    @Test func failedAssignmentChangesNothing() {
        let defaults = freshDefaults()
        let store = KeyBindingStore(defaults: defaults)
        #expect(throws: KeyBindingAssignmentError.self) { try store.assign("r", to: KeyBindingRef("archive", .key)) }
        #expect(defaults.data(forKey: KeyBindingStore.defaultsKey) == nil)
        #expect(store.binding("archive", .key) == "e")
    }
}
