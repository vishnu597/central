import CentralCore
import CentralSync
import CentralSyncTesting
import Foundation
import Testing

@Suite("Server drafts")
struct DraftSyncTests {
    let me = EmailAddress("me@example.com", name: "Me")
    let you = EmailAddress("you@example.com")

    func configuration() -> Outbox.Configuration {
        var configuration = outboxConfiguration()
        configuration.draftUploadDelay = 2
        configuration.draftRetryPolicy = RetryPolicy(baseDelay: 5, multiplier: 2, maxDelay: 60, maxAttempts: 3, jitter: 0)
        return configuration
    }

    func makeOutbox(_ persistence: any OperationPersistence = InMemoryOperationPersistence(),
                    provider: ScriptedMailProvider, clock: ManualClock) async throws -> Outbox {
        let outbox = Outbox(persistence: persistence, provider: provider, clock: clock, configuration: configuration(), random: .centered)
        try await outbox.start()
        return outbox
    }

    func edit(_ outbox: Outbox, _ id: OutgoingMessageID, body: String) async throws {
        var message = try #require(await outbox.message(id))
        message.body = MessageBody(plainText: body)
        try await outbox.saveDraft(message)
    }

    @Test func savesCoalesceIntoOneUploadOfTheLatestRevision() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = try await makeOutbox(provider: provider, clock: clock)
        let draft = try await outbox.createDraft(account: account, from: me, to: [you], subject: "Hi")
        for text in ["H", "He", "Hel", "Hello"] { try await edit(outbox, draft.id, body: text) }

        clock.advance(by: 1)
        #expect(await outbox.processDue().draftsUploaded == 0) // still inside the upload window
        clock.advance(by: 1)
        #expect(await outbox.processDue().draftsUploaded == 1)
        #expect(provider.draftCalls == [.create(header: draft.draftMessageIDHeader, revision: 4)])
        #expect(provider.serverDrafts.first?.content.body.plainText == "Hello")
        let synced = try #require(await outbox.message(draft.id)?.serverDraft)
        #expect(synced.status == .synced)
        #expect(synced.syncedRevision == 4)
        // Nothing new: no more traffic.
        clock.advance(by: 60)
        #expect(await outbox.processDue().draftsUploaded == 0)
    }

    @Test func createThenUpdateReusesTheServerDraftID() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = try await makeOutbox(provider: provider, clock: clock)
        let draft = try await outbox.createDraft(account: account, from: me, to: [you])
        try await edit(outbox, draft.id, body: "one")
        clock.advance(by: 2)
        await outbox.processDue()
        let id = try #require(await outbox.message(draft.id)?.serverDraft?.ref?.draftID)
        try await edit(outbox, draft.id, body: "two")
        clock.advance(by: 2)
        await outbox.processDue()
        #expect(provider.draftCalls.last == .update(draftID: id, revision: 2))
        #expect(provider.serverDrafts.count == 1)
        #expect(provider.serverDrafts.first?.content.body.plainText == "two")
        #expect(await outbox.message(draft.id)?.serverDraft?.ref?.draftID == id)
    }

    @Test func ambiguousCreateIsLookedUpInsteadOfDuplicated() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = try await makeOutbox(provider: provider, clock: clock)
        let draft = try await outbox.createDraft(account: account, from: me, to: [you])
        try await edit(outbox, draft.id, body: "hello")
        provider.scriptDraftSaves(.deliverThenFail(.timedOut))
        clock.advance(by: 2)
        await outbox.processDue()
        #expect(await outbox.message(draft.id)?.serverDraft?.createMayHaveSucceeded == true)

        clock.advance(by: 10)
        await outbox.processDue()
        #expect(provider.serverDrafts.count == 1) // the retry found it and updated it
        guard case .update = provider.draftCalls.last else { Issue.record("expected an update"); return }
        #expect(provider.draftCalls.contains(.find(header: draft.draftMessageIDHeader)))
        #expect(await outbox.message(draft.id)?.serverDraft?.status == .synced)
    }

    @Test func crashDuringCreateIsVerifiedAfterRelaunch() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let persistence = InMemoryOperationPersistence()
        let first = try await makeOutbox(persistence, provider: provider, clock: clock)
        let draft = try await first.createDraft(account: account, from: me, to: [you], subject: "Plan")
        try await edit(first, draft.id, body: "draft body")
        // Simulate dying mid-create: the write-ahead marker is on disk, the server has the draft.
        provider.scriptDraftSaves(.deliverThenHang)
        clock.advance(by: 2)
        await first.processDue()

        let second = try await makeOutbox(persistence, provider: provider, clock: clock)
        let restored = try #require(await second.message(draft.id))
        #expect(restored.body.plainText == "draft body")
        #expect(restored.subject == "Plan")
        #expect(restored.serverDraft?.createMayHaveSucceeded == true)
        clock.advance(by: 60)
        await second.processDue()
        #expect(provider.serverDrafts.count == 1)
        #expect(await second.message(draft.id)?.serverDraft?.ref != nil)
    }

    @Test func draftsAndTheirServerStateSurviveRelaunchInSQLite() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "sync.sqlite")
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let first = try await makeOutbox(try SQLiteOperationPersistence(url: url), provider: provider, clock: clock)
        let id = OutgoingMessageID()
        let draft = try await first.createDraft(
            id: id, account: account, from: me, to: [you], cc: [EmailAddress("cc@example.com")], bcc: [EmailAddress("bcc@example.com")],
            subject: "Re: Plan", body: MessageBody(plainText: "reply"), inReplyTo: "<p@x>", references: ["<p@x>"],
            conversationID: "t9", context: DraftContext(kind: .replyAll, source: "t9"))
        try await edit(first, draft.id, body: "reply, edited")
        clock.advance(by: 2)
        await first.processDue()

        let second = try await makeOutbox(try SQLiteOperationPersistence(url: url), provider: provider, clock: clock)
        let restored = try #require(await second.message(id))
        #expect(restored.bcc == [EmailAddress("bcc@example.com")])
        #expect(restored.cc == [EmailAddress("cc@example.com")])
        #expect(restored.context == DraftContext(kind: .replyAll, source: "t9"))
        #expect(restored.inReplyTo == "<p@x>")
        #expect(restored.body.plainText == "reply, edited")
        #expect(restored.serverDraft?.status == .synced)
        #expect(restored.serverDraft?.ref?.draftID == provider.serverDrafts.first?.ref.draftID)
        #expect(restored.messageIDHeader == draft.messageIDHeader)
    }

    @Test func sendDeliversOnceAndDeletesTheServerDraft() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = try await makeOutbox(provider: provider, clock: clock)
        let draft = try await outbox.createDraft(account: account, from: me, to: [you], subject: "Hi")
        try await edit(outbox, draft.id, body: "Hello")
        clock.advance(by: 2)
        await outbox.processDue()
        #expect(provider.serverDrafts.count == 1)

        try await outbox.send(draft.id, delay: 0)
        let report = await outbox.processDue()
        #expect(report.sent == 1)
        #expect(report.draftsDeleted == 1)
        #expect(provider.deliveredMessages.count == 1)
        #expect(provider.deliveredMessages.first?.messageIDHeader == draft.messageIDHeader)
        #expect(provider.deliveredMessages.first?.messageIDHeader != draft.draftMessageIDHeader)
        #expect(provider.serverDrafts.isEmpty)
        // Resending the same draft is a no-op.
        await #expect(throws: OutboxError.self) { try await outbox.send(draft.id, delay: 0) }
        await outbox.processDue()
        #expect(provider.deliveredMessages.count == 1)
    }

    @Test func sendingWhileAnUploadIsUnsentNeverUploadsAgain() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = try await makeOutbox(provider: provider, clock: clock)
        let draft = try await outbox.createDraft(account: account, from: me, to: [you])
        try await edit(outbox, draft.id, body: "quick")
        try await outbox.send(draft.id, delay: 0) // before the upload window elapsed
        clock.advance(by: 10)
        await outbox.processDue()
        #expect(provider.deliveredMessages.count == 1)
        #expect(provider.draftCalls.isEmpty)
        #expect(provider.serverDrafts.isEmpty)
    }

    @Test func discardDeletesTheServerDraftAndTheTombstone() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = try await makeOutbox(provider: provider, clock: clock)
        let draft = try await outbox.createDraft(account: account, from: me, to: [you])
        try await edit(outbox, draft.id, body: "nope")
        clock.advance(by: 2)
        await outbox.processDue()
        try await outbox.discardDraft(draft.id)
        #expect(await outbox.message(draft.id)?.status == .discarded)

        provider.failNextLookups() // no-op; deletes don't look up when the id is known
        await outbox.processDue()
        #expect(provider.serverDrafts.isEmpty)
        #expect(await outbox.message(draft.id) == nil)
    }

    @Test func discardOfANeverUploadedDraftIsImmediate() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = try await makeOutbox(provider: provider, clock: clock)
        let draft = try await outbox.createDraft(account: account, from: me, to: [you])
        try await outbox.discardDraft(draft.id)
        #expect(await outbox.message(draft.id) == nil)
        clock.advance(by: 60)
        await outbox.processDue()
        #expect(provider.draftCalls.isEmpty)
    }

    @Test func failedUploadKeepsTheLocalCopyAndShowsFailure() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = try await makeOutbox(provider: provider, clock: clock)
        let draft = try await outbox.createDraft(account: account, from: me, to: [you])
        try await edit(outbox, draft.id, body: "precious")
        provider.scriptDraftSaves(.fail(.permanent("quota")))
        clock.advance(by: 2)
        await outbox.processDue()
        let failed = try #require(await outbox.message(draft.id))
        #expect(failed.serverDraft?.status == .failed)
        #expect(failed.serverDraft?.lastError == "quota")
        #expect(failed.serverDraft?.createMayHaveSucceeded == false)
        #expect(failed.body.plainText == "precious")
        // The next edit tries again.
        try await edit(outbox, draft.id, body: "precious!")
        clock.advance(by: 2)
        await outbox.processDue()
        #expect(await outbox.message(draft.id)?.serverDraft?.status == .synced)
    }

    @Test func offlineUploadWaitsWithoutConsumingAttempts() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = try await makeOutbox(provider: provider, clock: clock)
        let draft = try await outbox.createDraft(account: account, from: me, to: [you])
        try await edit(outbox, draft.id, body: "x")
        provider.scriptDraftSaves(.fail(.offline), .fail(.offline))
        clock.advance(by: 2)
        #expect(await outbox.processDue().encounteredOffline)
        clock.advance(by: 5)
        await outbox.processDue()
        let sync = try #require(await outbox.message(draft.id)?.serverDraft)
        #expect(sync.status == .pending)
        #expect(sync.attempts == 0)
        #expect(sync.createMayHaveSucceeded == false)
        clock.advance(by: 5)
        await outbox.processDue()
        #expect(provider.serverDrafts.count == 1)
    }

    @Test func serverDeletedDraftIsRecreatedWhenEditedHere() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = try await makeOutbox(provider: provider, clock: clock)
        let draft = try await outbox.createDraft(account: account, from: me, to: [you])
        try await edit(outbox, draft.id, body: "a")
        clock.advance(by: 2)
        await outbox.processDue()
        let old = try #require(provider.serverDrafts.first?.ref.draftID)
        provider.editServerDraftElsewhere(old, delete: true)
        try await edit(outbox, draft.id, body: "b")
        clock.advance(by: 2)
        await outbox.processDue()
        #expect(provider.serverDrafts.count == 1)
        #expect(provider.serverDrafts.first?.content.body.plainText == "b")
        #expect(provider.serverDrafts.first?.ref.draftID != old)
    }

    // MARK: Edited elsewhere

    func syncedDraft(_ outbox: Outbox, _ provider: ScriptedMailProvider, _ clock: ManualClock) async throws -> OutgoingMessage {
        let draft = try await outbox.createDraft(account: account, from: me, to: [you], subject: "Mine")
        try await edit(outbox, draft.id, body: "local")
        clock.advance(by: 2)
        await outbox.processDue()
        return try #require(await outbox.message(draft.id))
    }

    @Test func ownVersionsAreNotMistakenForRemoteEdits() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = try await makeOutbox(provider: provider, clock: clock)
        _ = try await syncedDraft(outbox, provider, clock)
        clock.advance(by: 1)
        let plan = await outbox.reconcileServerDrafts(account: account, remote: provider.serverDrafts.map(\.ref), listedAt: clock.now)
        #expect(plan.isEmpty)
    }

    @Test func remoteEditOfACleanDraftIsAdopted() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = try await makeOutbox(provider: provider, clock: clock)
        let draft = try await syncedDraft(outbox, provider, clock)
        let serverID = try #require(draft.serverDraft?.ref?.draftID)
        provider.editServerDraftElsewhere(serverID, subject: "Theirs")
        clock.advance(by: 1)

        let plan = await outbox.reconcileServerDrafts(account: account, remote: provider.serverDrafts.map(\.ref), listedAt: clock.now)
        #expect(plan.changedRemotely == [draft.id])
        let adopted = try await outbox.adoptRemoteDraft(try #require(provider.remoteDraft(serverID)), into: draft.id, account: account, from: me)
        #expect(adopted.subject == "Theirs")
        #expect(!adopted.hasUnsyncedEdits) // adopting doesn't echo the content back up
        clock.advance(by: 60)
        #expect(await outbox.processDue().draftsUploaded == 0)
    }

    @Test func remoteEditWhileEditedHereKeepsBothVersions() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = try await makeOutbox(provider: provider, clock: clock)
        let draft = try await syncedDraft(outbox, provider, clock)
        let serverID = try #require(draft.serverDraft?.ref?.draftID)
        provider.editServerDraftElsewhere(serverID, subject: "Theirs")
        try await edit(outbox, draft.id, body: "my unsynced edit")
        clock.advance(by: 1)

        let plan = await outbox.reconcileServerDrafts(account: account, remote: provider.serverDrafts.map(\.ref), listedAt: clock.now)
        #expect(plan.conflicts == [draft.id])
        let (local, copy) = try await outbox.forkConflictedDraft(draft.id, remote: try #require(provider.remoteDraft(serverID)), from: me)
        #expect(local.body.plainText == "my unsynced edit")
        #expect(local.serverDraft?.ref == nil)
        #expect(copy.subject == "Theirs")
        #expect(copy.serverDraft?.ref?.draftID == serverID)
        clock.advance(by: 5)
        await outbox.processDue()
        // Their version is untouched on the server; ours became a second server draft.
        #expect(provider.serverDrafts.count == 2)
        #expect(provider.serverDrafts.contains { $0.ref.draftID == serverID && $0.content.subject == "Theirs" })
        #expect(provider.serverDrafts.contains { $0.content.body.plainText == "my unsynced edit" })
    }

    @Test func remoteDeleteRemovesCleanDraftButKeepsOpenOne() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = try await makeOutbox(provider: provider, clock: clock)
        let clean = try await syncedDraft(outbox, provider, clock)
        let open = try await syncedDraft(outbox, provider, clock)
        for ref in provider.serverDrafts.map(\.ref) { provider.editServerDraftElsewhere(ref.draftID, delete: true) }
        clock.advance(by: 1)

        let plan = await outbox.reconcileServerDrafts(account: account, remote: [], listedAt: clock.now, open: [open.id])
        #expect(plan.removed == [clean.id])
        #expect(plan.detached == [open.id])
        #expect(await outbox.message(clean.id) == nil)
        clock.advance(by: 1)
        await outbox.processDue()
        #expect(provider.serverDrafts.count == 1) // the open one was re-created
    }

    @Test func listingsOlderThanTheLastUploadAreIgnored() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = try await makeOutbox(provider: provider, clock: clock)
        let listedAt = clock.now
        let draft = try await syncedDraft(outbox, provider, clock)
        let plan = await outbox.reconcileServerDrafts(account: account, remote: [], listedAt: listedAt)
        #expect(plan.isEmpty)
        #expect(await outbox.message(draft.id) != nil)
    }

    @Test func adoptingAServerOnlyDraftIsIdempotent() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = try await makeOutbox(provider: provider, clock: clock)
        let ref = RemoteDraftRef(draftID: "r-9", messageID: "m-9", conversationID: "t-9", version: "m-9")
        let remote = RemoteDraft(ref: ref, message: RemoteMessage(
            providerMessageId: "m-9", providerThreadId: "t-9", inReplyTo: "<parent@x>", references: ["<parent@x>"],
            to: [you], subject: "Re: Lunch", bodyText: "Sure", internalDate: Date(), isDraft: true))
        let first = try await outbox.adoptRemoteDraft(remote, account: account, from: me)
        let second = try await outbox.adoptRemoteDraft(remote, account: account, from: me)
        #expect(first.id == second.id)
        #expect(first.context?.kind == .reply)
        #expect(first.conversationID == "t-9")
        #expect(first.from == me)
        #expect(await outbox.trackedDraft(account: account, serverMessageID: "m-9")?.id == first.id)
    }
}

@Suite("Server drafts: undo discard")
struct UndoDiscardTests {
    @Test func restoringADiscardedDraftKeepsItAndItsServerCopy() async throws {
        let clock = ManualClock(), provider = ScriptedMailProvider()
        let outbox = Outbox(persistence: InMemoryOperationPersistence(), provider: provider, clock: clock,
                            configuration: outboxConfiguration(), random: .centered)
        try await outbox.start()
        var draft = try await outbox.createDraft(account: account, from: EmailAddress("me@example.com"), to: [EmailAddress("y@example.com")])
        draft.body = MessageBody(plainText: "keep me")
        try await outbox.saveDraft(draft)
        clock.advance(by: 10)
        await outbox.processDue()
        try await outbox.discardDraft(draft.id)
        let restored = try #require(try await outbox.restoreDiscardedDraft(draft.id))
        #expect(restored.status == .draft)
        clock.advance(by: 10)
        await outbox.processDue()
        #expect(provider.serverDrafts.count == 1)
        #expect(await outbox.message(draft.id)?.body.plainText == "keep me")
    }
}
