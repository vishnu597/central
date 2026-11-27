import CentralCore
import CentralSync
import CentralSyncTesting
import Foundation
import Testing

@Suite("Undo")
struct UndoTests {
    let a = key("a")
    let b = key("b")

    @Test func undoInsideGraceWindowCancelsWithoutNetwork() async throws {
        let h = try await QueueHarness(conversations: [a: .init(), b: .init()])
        let receipt = try await h.queue.enqueue(.archive, on: [a, b])
        let record = try #require(receipt.undoRecord)
        #expect(record.title == "Undo Archive")

        h.clock.advance(by: 2)
        let outcome = try await h.queue.undo(record)
        #expect(Set(outcome.cancelledBeforeSendKeys) == [a, b])
        #expect(await h.local.state(of: a)?.location == .inbox)
        h.clock.advance(by: 60)
        await h.queue.processDue()
        #expect(h.provider.performCalls.isEmpty)
    }

    @Test func undoAfterSendEnqueuesInverse() async throws {
        let h = try await QueueHarness(conversations: [a: .init(labels: ["keep"])])
        let receipt = try await h.queue.enqueue(.removeLabel("keep"), on: [a])
        h.clock.advance(by: 5)
        await h.queue.processDue()
        #expect(h.provider.serverState(for: a)?.labels == [])

        let outcome = try await h.queue.undo(try #require(receipt.undoRecord))
        #expect(outcome.revertedKeys == [a])
        #expect(outcome.cancelledBeforeSendKeys.isEmpty)
        #expect(await h.local.state(of: a)?.labels == ["keep"])
        // Inverse goes out immediately (no second grace window).
        await h.queue.processDue()
        #expect(h.provider.performCalls.map(\.action) == [.removeLabel("keep"), .addLabel("keep")])
        #expect(h.provider.serverState(for: a)?.labels == ["keep"])
    }

    @Test func undoRestoresMixedPriorStatesPerConversation() async throws {
        let h = try await QueueHarness(conversations: [
            a: .init(location: .inbox), b: .init(location: .folder("Later")),
        ])
        let receipt = try await h.queue.enqueue(.trash, on: [a, b])
        h.clock.advance(by: 5)
        await h.queue.processDue()
        _ = try await h.queue.undo(try #require(receipt.undoRecord))
        await h.queue.processDue()
        #expect(h.provider.serverState(for: a)?.location == .inbox)
        #expect(h.provider.serverState(for: b)?.location == .folder("Later"))
    }

    @Test func permanentDeleteIsUndoableOnlyBeforeSend() async throws {
        let h = try await QueueHarness(conversations: [a: .init(isStarred: true), b: .init()])
        let first = try await h.queue.enqueue(.deletePermanently, on: [a])
        #expect(await h.local.state(of: a) == nil)
        let outcome = try await h.queue.undo(try #require(first.undoRecord))
        #expect(outcome.cancelledBeforeSendKeys == [a])
        #expect(await h.local.state(of: a)?.isStarred == true)

        let second = try await h.queue.enqueue(.deletePermanently, on: [b])
        h.clock.advance(by: 5)
        await h.queue.processDue()
        let late = try await h.queue.undo(try #require(second.undoRecord))
        #expect(late.notUndoableKeys == [b])
    }

    @Test func undoStackIsBounded() {
        var stack = UndoStack(maxDepth: 2)
        for index in 0..<5 {
            stack.push(UndoEntry(kind: .send(OutgoingMessageID()), title: "\(index)", createdAt: Date()))
        }
        #expect(stack.entries.map(\.title) == ["3", "4"])
        #expect(stack.popLast()?.title == "4")
    }
}
