import CentralAuth
import CentralMail
import CentralMailLive
import CentralSync
import Foundation

/// The app's own read/write path, in process: `MailEnvironment` → `LiveMailboxDataSource`
/// → CentralStore / SyncEngine, opened on the synthetic store with no OAuth clients and the
/// network reported offline, so nothing can leave the machine.
enum DataPath {
    static func environment(_ directory: URL) throws -> MailEnvironment {
        try MailEnvironment(directory: directory, auth: AuthConfiguration(google: nil, microsoft: nil),
                            credentials: NoCredentials(), reachability: FakeReachability(isOnline: false))
    }

    /// Open the environment, read accounts + mailboxes + the first page of the unified inbox:
    /// what the app does between `init` and its first list.
    static func launch(_ directory: URL) async throws -> Int {
        let env = try environment(directory)
        async let accounts = env.data.accounts()
        async let mailboxes = env.data.mailboxes()
        let page = await env.data.conversations(in: .unified(.inbox), after: nil, limit: 200)
        _ = await (accounts, mailboxes)
        await env.stop()
        return page.items.count
    }

    /// Conversation keys spread over the inbox (first pages and deep pages).
    static func sampleKeys(_ data: LiveMailboxDataSource, pages: Int) async -> [ConversationKey] {
        var keys: [ConversationKey] = []
        var cursor: ListCursor?
        for _ in 0 ..< pages {
            let page = await data.conversations(in: .unified(.inbox), after: cursor, limit: 200)
            keys += page.items.map(\.id)
            guard let next = page.next else { break }
            cursor = next
        }
        return keys
    }

    /// What one search keystroke runs, as typed: every prefix of each query from two
    /// characters on, plus operator queries.
    static let typedQueries: [String] = ["budget", "invoice", "quarterly report", "alex", "contract review", "flight"]
    static let operatorQueries: [SearchQuery] = [
        SearchQuery(tokens: [SearchToken(key: .from, value: "alex")], text: "budget"),
        SearchQuery(tokens: [SearchToken(key: .has, value: "attachment")], text: "invoice"),
        SearchQuery(tokens: [SearchToken(key: .is, value: "unread")], text: "proposal"),
        SearchQuery(tokens: [SearchToken(key: .subject, value: "roadmap")], text: ""),
    ]
    static var keystrokes: [SearchQuery] {
        var result: [SearchQuery] = []
        for q in typedQueries {
            for n in 2 ... q.count { result.append(SearchQuery.parse(String(q.prefix(n)))) }
        }
        return result + operatorQueries
    }
}

/// Never holds credentials; the benchmark never signs in.
struct NoCredentials: CredentialStore {
    func load(accountID: String) async throws -> OAuthCredential? { nil }
    func save(_ credential: OAuthCredential, accountID: String) async throws {}
    func delete(accountID: String) async throws {}
}
