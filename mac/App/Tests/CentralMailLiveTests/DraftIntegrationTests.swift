import CentralCore
import CentralMail
import CentralMailLive
import CentralSync
import Foundation
import Testing

/// Drafts end to end over the real Gmail provider against the fake Gmail server:
/// local autosave → server draft (create, then update) → Drafts list → relaunch → resume → send.
/// Bodies are base64 in the MIME the builder writes.
private func mimeContains(_ raw: String?, _ text: String) -> Bool {
    guard let raw else { return false }
    return raw.contains(Data(text.utf8).base64EncodedString()) || raw.contains(text)
}

@Suite struct DraftIntegrationTests {
    let gmail = FakeGmail()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("central-drafts-\(UUID().uuidString)")

    init() {
        gmail.add(.init(id: "m1", threadID: "t1", labels: ["INBOX"], from: "Alice <alice@example.com>", to: "me@example.com",
                        subject: "Quarterly report", body: "Numbers attached.", date: Date().addingTimeInterval(-600)))
    }

    private func environment() throws -> MailEnvironment {
        var outbox = Outbox.Configuration()
        outbox.draftUploadDelay = 0
        outbox.undoSendDelay = 0
        return try MailEnvironment(
            directory: directory, auth: AuthConfiguration(google: nil, microsoft: nil), credentials: MemoryCredentials(),
            reachability: FakeReachability(isOnline: true), lifecycle: nil, session: gmail.session,
            gmailBaseURL: gmail.baseURL, outboxConfiguration: outbox, draftReconcileDelay: .seconds(3_600))
    }

    private func connect(_ env: MailEnvironment) async throws -> Account {
        try await env.engine.start(runLoop: false)
        let account = try await env.addAccount(kind: .gmail, signedInAs: AccountID("acct-1"), tokens: StaticTokens())
        await env.coordinator.waitForIdle(account.id)
        return account
    }

    @Test func draftSyncsResumesAfterRelaunchAndSendsOnce() async throws {
        var env = try environment()
        let account = try await connect(env)
        let reply = ConversationKey(account: account.id, conversation: "t1")
        var draft = ComposeDraft(mode: .reply(reply), fromAccountID: account.id, to: ["alice@example.com"],
                                 bcc: ["boss@example.com"], subject: "Re: Quarterly report", body: "First thoughts")
        _ = try await env.data.saveDraft(draft)
        _ = await env.engine.drainNow()
        #expect(gmail.draftIDs.count == 1)
        let serverID = try #require(gmail.draftIDs.first)
        #expect(mimeContains(gmail.draftRaw(serverID), "First thoughts"))
        #expect(gmail.draftRaw(serverID)?.contains("In-Reply-To: <m1@example.com>") == true)

        draft.body = "Second thoughts"
        _ = try await env.data.saveDraft(draft)
        _ = await env.engine.drainNow()
        #expect(gmail.draftIDs == [serverID]) // updated in place, not duplicated
        #expect(gmail.draftRequests == ["POST \(serverID)", "PUT \(serverID)"])
        #expect(mimeContains(gmail.draftRaw(serverID), "Second thoughts"))

        let rows = await env.data.conversations(in: .unified(.drafts))
        #expect(rows.map(\.subject) == ["Re: Quarterly report"])
        #expect(rows.first?.id.localDraftID == draft.id)
        await env.stop()

        // Relaunch over the same directory: the draft comes back with everything.
        env = try environment()
        _ = try await connect(env)
        let resumed = try #require(await env.data.resumeDraft(.localDraft(draft.id, account: account.id)))
        #expect(resumed.id == draft.id)
        #expect(resumed.mode == .reply(reply))
        #expect(resumed.to == ["alice@example.com"])
        #expect(resumed.bcc == ["boss@example.com"])
        #expect(resumed.subject == "Re: Quarterly report")
        #expect(resumed.body == "Second thoughts")

        await env.data.send(resumed)
        await env.data.send(resumed) // a double-send is a no-op
        _ = await env.engine.drainNow()
        _ = await env.engine.drainNow()
        #expect(gmail.sentMessages.count == 1)
        #expect(mimeContains(gmail.sentMessages.first, "Second thoughts"))
        #expect(gmail.sentMessages.first?.contains("Message-ID: <draft.") == false) // sent under the send key, not the draft header
        #expect(gmail.draftIDs.isEmpty) // no leftover draft
        #expect(await env.data.conversations(in: .unified(.drafts)).isEmpty)
        await env.stop()
    }

    @Test func discardDeletesTheServerDraft() async throws {
        let env = try environment()
        let account = try await connect(env)
        let draft = ComposeDraft(mode: .new, fromAccountID: account.id, to: ["bob@example.com"], subject: "Lunch?")
        _ = try await env.data.saveDraft(draft)
        _ = await env.engine.drainNow()
        #expect(gmail.draftIDs.count == 1)
        await env.data.discardDraft(draft.id)
        #expect(await env.data.conversations(in: .unified(.drafts)).isEmpty)
        _ = await env.engine.drainNow()
        #expect(gmail.draftIDs.isEmpty)
        await env.stop()
    }

    @Test func serverDraftFromAnotherDeviceOpensOnceAndIsNotDuplicated() async throws {
        gmail.addDraft(id: "r-web", message: .init(id: "dm-web", threadID: "tw", labels: ["DRAFT"], from: "me@example.com",
                                                   to: "carol@example.com", subject: "Offsite agenda", body: "Started on the web",
                                                   date: Date().addingTimeInterval(-60)))
        let env = try environment()
        let account = try await connect(env)
        let before = await env.data.conversations(in: .unified(.drafts))
        #expect(before.map(\.subject) == ["Offsite agenda"])
        let row = try #require(before.first)

        let opened = try #require(await env.data.resumeDraft(row.id))
        #expect(opened.to == ["carol@example.com"])
        #expect(opened.body.contains("Started on the web"))
        let again = await env.data.resumeDraft(row.id)
        #expect(again?.id == opened.id)

        // The store row and the adopted local draft are the same draft: one row.
        let after = await env.data.conversations(in: .unified(.drafts))
        #expect(after.count == 1)
        #expect(after.first?.id.localDraftID == opened.id)

        // Editing it updates the existing server draft instead of creating another.
        var edited = opened
        edited.body = "Finished on the Mac"
        _ = try await env.data.saveDraft(edited)
        _ = await env.engine.drainNow()
        #expect(gmail.draftIDs == ["r-web"])
        #expect(mimeContains(gmail.draftRaw("r-web"), "Finished on the Mac"))
        _ = account
        await env.stop()
    }
}
