import CentralCore
import CentralSync
import CentralSyncTesting
import Foundation
import Synchronization
import Testing

let account: AccountID = "acct-1"
let otherAccount: AccountID = "acct-2"

func key(_ id: String, _ account: AccountID = account) -> ConversationKey {
    ConversationKey(account: account, conversation: ConversationID(id))
}

/// Zero-jitter policy: 1s, 2s, 4s, ...
let deterministicRetry = RetryPolicy(baseDelay: 1, multiplier: 2, maxDelay: 60, maxAttempts: 4, jitter: 0)

func queueConfiguration(grace: TimeInterval = 5) -> MailboxOperationQueue.Configuration {
    var configuration = MailboxOperationQueue.Configuration()
    configuration.undoGraceWindow = grace
    configuration.retryPolicy = deterministicRetry
    configuration.offlineRetryDelay = 5
    return configuration
}

func outboxConfiguration(undoDelay: TimeInterval = 10) -> Outbox.Configuration {
    var configuration = Outbox.Configuration()
    configuration.undoSendDelay = undoDelay
    configuration.retryPolicy = RetryPolicy(baseDelay: 2, multiplier: 2, maxDelay: 60, maxAttempts: 3, jitter: 0)
    configuration.offlineRetryDelay = 5
    return configuration
}

/// A queue wired to fakes. `restart()` simulates relaunching over the same persistence.
struct QueueHarness {
    let clock: ManualClock
    let local: InMemoryLocalMailbox
    let provider: ScriptedMailProvider
    let persistence: any OperationPersistence
    let queue: MailboxOperationQueue

    init(
        conversations: [ConversationKey: ConversationState],
        persistence: any OperationPersistence = InMemoryOperationPersistence(),
        clock: ManualClock = ManualClock(),
        provider: ScriptedMailProvider? = nil,
        local: InMemoryLocalMailbox? = nil,
        grace: TimeInterval = 5
    ) async throws {
        self.clock = clock
        self.local = local ?? InMemoryLocalMailbox(conversations)
        self.provider = provider ?? ScriptedMailProvider(server: conversations)
        self.persistence = persistence
        queue = MailboxOperationQueue(
            persistence: persistence, local: self.local, provider: self.provider, clock: clock,
            configuration: queueConfiguration(grace: grace), random: .centered)
        try await queue.start()
    }
}

/// Records values from @Sendable callbacks.
final class Recorder<Value: Sendable>: Sendable {
    private let storage = Mutex<[Value]>([])
    func append(_ value: Value) { storage.withLock { $0.append(value) } }
    var values: [Value] { storage.withLock { $0 } }
}

/// Polls `condition` (yielding / briefly sleeping in real time) until true or timeout.
func eventually(
    timeout: Duration = .seconds(5), _ condition: @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "CentralSyncTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
