import CentralCore
import CentralSync
import Foundation
import Testing

struct TestContext: Sendable {
    var hasSelection: Bool
}

@Suite("Command registry")
struct CommandRegistryTests {
    func makeRegistry(store: (any KeyBindingStore)? = nil, ran: Recorder<CommandID>? = nil) throws
        -> CommandRegistry<TestContext>
    {
        let registry = try CommandRegistry<TestContext>(bindingStore: store)
        for descriptor in StandardCommands.all {
            let needsSelection = descriptor.category == .mailbox
            try registry.register(
                Command(
                    descriptor,
                    isAvailable: { !needsSelection || $0.hasSelection },
                    perform: { _ in ran?.append(descriptor.id) }))
        }
        return registry
    }

    @Test func standardCatalogueHasNoConflicts() throws {
        let registry = try makeRegistry()
        #expect(registry.conflicts().isEmpty)
        #expect(Set(StandardCommands.all.map(\.id)).count == StandardCommands.all.count)
    }

    @Test func duplicateRegistrationThrows() throws {
        let registry = try makeRegistry()
        #expect(throws: CommandRegistryError.duplicateCommand(StandardCommands.archive.id)) {
            try registry.register(Command(StandardCommands.archive, perform: { _ in }))
        }
    }

    @Test func resolvesSingleKeysAndSequences() throws {
        let registry = try makeRegistry()
        let context = TestContext(hasSelection: true)
        let g = KeyChord(key: "g")
        guard case .pending = registry.resolve([g], scope: .conversationList, context: context) else {
            Issue.record("expected pending for g")
            return
        }
        guard case .command(let inbox) = registry.resolve([g, KeyChord(key: "i")], scope: .conversationList, context: context)
        else {
            Issue.record("expected g i")
            return
        }
        #expect(inbox.id == StandardCommands.goToInbox.id)

        let archiveBinding = try #require(StandardCommands.archive.defaultBinding)
        guard case .command(let archive) = registry.resolve(archiveBinding.chords, scope: .conversationList, context: context)
        else {
            Issue.record("expected archive")
            return
        }
        #expect(archive.id == StandardCommands.archive.id)
    }

    @Test func unavailableCommandsAreSkipped() async throws {
        let registry = try makeRegistry()
        let none = TestContext(hasSelection: false)
        let archiveBinding = try #require(StandardCommands.archive.defaultBinding)
        if case .command = registry.resolve(archiveBinding.chords, scope: .conversationList, context: none) {
            Issue.record("archive should be unavailable without a selection")
        }
        await #expect(throws: CommandRegistryError.unavailable(StandardCommands.archive.id)) {
            try await registry.perform(StandardCommands.archive.id, context: none)
        }
        let archiveID = StandardCommands.archive.id
        #expect(!registry.search("archive", context: none).contains { $0.command.id == archiveID })
        let withUnavailable = registry.search("archive", context: none, includeUnavailable: true)
        #expect(withUnavailable.first { $0.command.id == archiveID }?.isAvailable == false)
        // Available "Go to Archive" outranks the unavailable mailbox action.
        #expect(withUnavailable.first?.command.id == StandardCommands.goToArchive.id)
    }

    @Test func paletteSearchRanksAndRuns() async throws {
        let ran = Recorder<CommandID>()
        let registry = try makeRegistry(ran: ran)
        let context = TestContext(hasSelection: true)
        let results = registry.search("arch", context: context)
        #expect(results.first?.command.id == StandardCommands.archive.id)
        try await registry.perform(StandardCommands.archive.id, context: context)
        #expect(ran.values == [StandardCommands.archive.id])
        #expect(registry.search("", context: context).count > 10)
    }

    @Test func overridesPersistAsJSONAndReload() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "keybindings.json")

        let registry = try makeRegistry(store: JSONFileKeyBindingStore(url: url))
        let archiveID = StandardCommands.archive.id
        let conflicts = try registry.setBinding("cmd+shift+a", for: archiveID)
        #expect(conflicts.isEmpty)
        try registry.setBinding(nil, for: StandardCommands.toggleStar.id)

        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let overrides = json?["overrides"] as? [String: Any]
        #expect(json?["version"] as? Int == 1)
        #expect(overrides?[archiveID.rawValue] as? String == "shift+cmd+a")
        #expect(overrides?[StandardCommands.toggleStar.id.rawValue] is NSNull)

        let reloaded = try makeRegistry(store: JSONFileKeyBindingStore(url: url))
        #expect(reloaded.binding(for: archiveID) == KeyBinding("cmd+shift+a"))
        #expect(reloaded.binding(for: StandardCommands.toggleStar.id) == nil)

        try reloaded.resetBinding(for: archiveID)
        #expect(reloaded.binding(for: archiveID) == StandardCommands.archive.defaultBinding)
        let third = try makeRegistry(store: JSONFileKeyBindingStore(url: url))
        #expect(third.binding(for: archiveID) == StandardCommands.archive.defaultBinding)
    }

    @Test func rebindingReportsConflicts() throws {
        let registry = try makeRegistry(store: InMemoryKeyBindingStore())
        let starBinding = try #require(registry.binding(for: StandardCommands.toggleStar.id))
        let conflicts = try registry.setBinding(starBinding, for: StandardCommands.archive.id)
        #expect(conflicts == [StandardCommands.toggleStar.id])
        #expect(registry.conflicts().count == 1)
    }

    @Test func keyBindingParsing() throws {
        let binding = try KeyBinding(parsing: "Command+Shift+K")
        #expect(binding.description == "shift+cmd+k")
        #expect(try KeyBinding(parsing: "g i").isSequence)
        #expect(throws: KeyBindingParseError.self) { try KeyBinding(parsing: "hyper+k") }
    }
}
