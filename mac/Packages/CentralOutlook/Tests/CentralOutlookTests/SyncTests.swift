import Foundation
import Testing
@testable import CentralOutlook

struct SyncTests {
    @Test func newestFirstBackfillAndIncrementalPatches() async throws {
        let h = try await Harness.make([
            .fixture("delta-page1") {
                #expect(query($0, "$orderby") == "receivedDateTime desc")
                #expect($0.value(forHTTPHeaderField: "Prefer")?.contains("odata.maxpagesize=50") == true)
            },
            .fixture("delta-final") { #expect(query($0, "$skiptoken") == "page2"); #expect(query($0, "$select") == nil) },
            .fixture("delta-incremental") { #expect(query($0, "$deltatoken") == "checkpoint") }
        ])
        let events = Recorder<GraphSyncEvent>()
        try await h.provider.sync { await events.add($0) }
        let initial = await events.values
        #expect(initial.count == 3)
        guard case .beginFullResync(let folder, _) = initial[0],
              case .page(let first) = initial[1], case .page(let final) = initial[2] else { Issue.record("Missing initial pages"); return }
        #expect(folder == "inbox"); #expect(first.upserts.map(\.id) == ["new"])
        #expect(first.phase == .initial && !first.isComplete && first.checkpoint.nextLink != nil)
        #expect(final.isComplete && final.checkpoint.deltaLink != nil && final.processedCount == 3)
        #expect(final.removedIDs == ["removed"])
        let incremental = Recorder<GraphSyncEvent>()
        try await h.provider.sync(folderID: "inbox", checkpoint: final.checkpoint) { await incremental.add($0) }
        let update = await incremental.values
        guard case .page(let patch) = try #require(update.first) else { Issue.record("Missing incremental page"); return }
        #expect(patch.phase == .incremental && patch.isComplete)
        #expect(patch.upserts.first?.subject == nil)
        #expect(patch.upserts.first?.isRead == true)
        #expect(patch.removedIDs == ["old"])
        await h.done()
    }
    @Test(arguments: [410, 400]) func expiredDeltaRestartsFullSnapshot(status: Int) async throws {
        let h = try await Harness.make([
            .init(##"{"error":{"code":"syncStateNotFound"}}"##, status: status),
            .fixture("delta-page1") { #expect(query($0, "$deltatoken") == nil) }, .fixture("delta-final")
        ])
        let checkpoint = GraphSyncCheckpoint(folderID: "inbox", deltaLink: URL(string: "https://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages/delta?$deltatoken=expired")!)
        let events = Recorder<GraphSyncEvent>()
        try await h.provider.sync(folderID: "inbox", checkpoint: checkpoint) { await events.add($0) }
        let result = await events.values
        guard case .beginFullResync = result.first else { Issue.record("Missing full resync signal"); return }
        guard case .page(let page) = result.last else { Issue.record("Missing completed snapshot"); return }
        #expect(page.phase == .initial && page.isComplete)
        await h.done()
    }
    @Test func interruptedBackfillResumesAtCommittedPage() async throws {
        let h = try await Harness.make([.fixture("delta-page1"), .fixture("delta-final") {
            #expect(query($0, "$skiptoken") == "page2")
        }])
        let saved = Recorder<GraphSyncCheckpoint>()
        await #expect(throws: CancellationError.self) {
            try await h.provider.sync { event in
                if case .page(let page) = event { await saved.add(page.checkpoint); throw CancellationError() }
            }
        }
        let checkpoint = try #require(await saved.values.first)
        let events = Recorder<GraphSyncEvent>()
        try await h.provider.sync(folderID: "inbox", checkpoint: checkpoint) { await events.add($0) }
        #expect(await events.values.count == 1)
        guard case .page(let page) = await events.values.first else { Issue.record("Missing resumed page"); return }
        #expect(page.phase == .initial && page.processedCount == 3)
        await h.done()
    }
    @Test func repeated410AndMalformedPagesFailWithoutLooping() async throws {
        let h = try await Harness.make([.init("{}", status: 410), .init("{}", status: 410)])
        await #expect(throws: GraphHTTPError.self) { try await h.provider.sync { _ in } }
        await h.done()
        let malformed = try await Harness.make([.init(##"{"value":[]}"##)])
        await #expect(throws: OutlookError.self) { try await malformed.provider.sync { _ in } }
        await malformed.done()
    }
    @Test func folderCheckpointCannotCrossAccountsOrFolders() async throws {
        let h = try await Harness.make([])
        let checkpoint = GraphSyncCheckpoint(folderID: "archive", deltaLink: URL(string: "https://graph.microsoft.com/v1.0/me/mailFolders/archive/messages/delta?$deltatoken=x")!)
        await #expect(throws: OutlookError.self) { try await h.provider.sync(folderID: "inbox", checkpoint: checkpoint) { _ in } }
        await h.done()
    }
}
