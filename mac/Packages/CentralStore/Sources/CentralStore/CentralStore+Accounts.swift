import CentralCore
import Foundation
import GRDB

// MARK: - Send identities

extension CentralStore {
    /// Send-as identities, primary first, for one account or all of them (in sidebar order).
    public func sendIdentities(accountID: AccountID? = nil) async throws -> [SendIdentity] {
        try await dbPool.read { db in
            var sql = """
                SELECT s.* FROM sendIdentity s JOIN account a ON a.id = s.accountId
                """
            var args: [any DatabaseValueConvertible] = []
            if let accountID { sql += " WHERE s.accountId = ?"; args.append(accountID) }
            sql += " ORDER BY a.sortOrder, a.createdAt, s.isPrimary DESC, s.sortOrder, s.address"
            return try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)).map(Self.identity)
        }
    }

    /// Replaces the account's identities with what the provider reported, keeping every
    /// signature the user edited for an address that still exists. Aliases also become the
    /// account's `aliases`, so mail sent from them counts as "from me".
    public func replaceSendIdentities(_ identities: [SendIdentity], accountID: AccountID) async throws {
        try await dbPool.write { db in
            guard var account = try Account.fetchOne(db, key: accountID) else { throw CentralStoreError.accountNotFound(accountID) }
            let custom = try Dictionary(
                Row.fetchAll(db, sql: "SELECT address, customSignature FROM sendIdentity WHERE accountId = ? AND customSignature IS NOT NULL",
                             arguments: [accountID]).map { (($0["address"] as String).lowercased(), $0["customSignature"] as String) },
                uniquingKeysWith: { a, _ in a })
            try db.execute(sql: "DELETE FROM sendIdentity WHERE accountId = ?", arguments: [accountID])
            var seen = Set<String>()
            for (index, identity) in identities.enumerated() where seen.insert(identity.address.lowercased()).inserted {
                try db.execute(sql: """
                    INSERT INTO sendIdentity (accountId, address, displayName, replyTo, isPrimary, isDefault,
                                              providerSignature, customSignature, sortOrder)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [accountID, identity.address, identity.displayName, identity.replyTo, identity.isPrimary,
                                     identity.isDefault, identity.providerSignature,
                                     identity.customSignature ?? custom[identity.address.lowercased()], index])
            }
            let aliases = identities.filter { !$0.isPrimary && !$0.matches(account.emailAddress) }.map(\.address)
            if Set(aliases.map { $0.lowercased() }) != Set(account.aliases.map { $0.lowercased() }) {
                let old = account.ownAddresses
                account.aliases = aliases
                try account.update(db)
                if old != account.ownAddresses { try MailWriter.recomputeFromMe(db, account: account) }
            }
        }
    }

    /// Saves the user's signature for one address (`nil` returns to the provider's).
    public func setSignature(_ signature: String?, accountID: AccountID, address: String) async throws {
        try await dbPool.write { db in
            guard let account = try Account.fetchOne(db, key: accountID) else { throw CentralStoreError.accountNotFound(accountID) }
            try db.execute(sql: """
                INSERT INTO sendIdentity (accountId, address, displayName, isPrimary, customSignature)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT (accountId, address) DO UPDATE SET customSignature = excluded.customSignature
                """, arguments: [accountID, address, account.displayName,
                                 account.emailAddress.caseInsensitiveCompare(address) == .orderedSame, signature])
        }
    }

    private static func identity(_ row: Row) -> SendIdentity {
        SendIdentity(accountID: row["accountId"], address: row["address"], displayName: row["displayName"],
                     replyTo: row["replyTo"], isPrimary: row["isPrimary"], isDefault: row["isDefault"],
                     providerSignature: row["providerSignature"], customSignature: row["customSignature"])
    }
}

// MARK: - Contacts

/// A person the user has exchanged mail with, for recipient autocomplete.
public struct ContactSuggestion: Sendable, Hashable {
    public var address: String
    public var name: String
    /// Messages the user sent to them, and received from them (all accounts unless filtered).
    public var sentCount: Int
    public var receivedCount: Int
    public var lastSeen: Date
}

extension CentralStore {
    /// Contacts whose name or address has a word starting with each term of `text`, plus the
    /// user's own addresses and send-as aliases (self-send is legitimate). Ranked so that:
    /// people the user has sent to (and the user's own addresses) come first; within that,
    /// address matches beat display-name-only matches, then frequency and recency (sending
    /// counts most). Senders that never got mail from the user and only borrow one of the
    /// user's own names or addresses as their display name (a common phishing pattern) are
    /// hidden when they wrote once and pushed to the bottom otherwise.
    /// An FTS5 prefix probe; safe to call on every keystroke.
    public func contactSuggestions(matching text: String, accountID: AccountID? = nil, limit: Int = 8,
                                   now: Date = Date()) async throws -> [ContactSuggestion] {
        guard let match = ContactIndex.matchExpression(text) else { return [] }
        let terms = ContactIndex.terms(text)
        return try await dbPool.read { db in
            var args: [any DatabaseValueConvertible] = [match]
            var accountClause = ""
            if let accountID { accountClause = " AND c.accountId = ?"; args.append(accountID) }
            // Over-fetch so re-ranking can lift address matches out of a crowd of name-only hits.
            args += [now.timeIntervalSince1970, max(limit * 8, 64)]
            var hits = try Row.fetchAll(db, sql: """
                SELECT c.address, c.name, SUM(c.sentCount) AS sent, SUM(c.receivedCount) AS received, MAX(c.lastSeen) AS seen
                FROM contact_fts JOIN contact c ON c.id = contact_fts.rowid
                WHERE contact_fts MATCH ?\(accountClause)
                GROUP BY c.address
                ORDER BY (SUM(c.sentCount) * 3 + SUM(c.receivedCount) + 1.0)
                         / (1.0 + MAX(0, ? - MAX(c.lastSeen)) / 2592000.0) DESC, seen DESC
                LIMIT ?
                """, arguments: StatementArguments(args)).map { row in
                ContactSuggestion(address: row["address"], name: row["name"], sentCount: row["sent"],
                                  receivedCount: row["received"], lastSeen: Date(timeIntervalSince1970: row["seen"]))
            }

            // The user's own identities: candidates in their own right, and the names an impersonator borrows.
            var accounts = try Account.fetchAll(db)
            if let accountID { accounts = accounts.filter { $0.id == accountID } }
            var own: [String: String] = [:]  // lower-cased address -> display name
            for account in accounts {
                for address in [account.emailAddress] + account.aliases where own[address.lowercased()] == nil {
                    own[address.lowercased()] = account.displayName
                }
            }
            let accountIDs = Set(accounts.map(\.id.rawValue))
            for row in try Row.fetchAll(db, sql: "SELECT accountId, address, displayName FROM sendIdentity") {
                let address = (row["address"] as String).lowercased()
                guard accountIDs.contains(row["accountId"] as String) else { continue }
                if own[address]?.isEmpty ?? true { own[address] = row["displayName"] }
            }
            var ownNames = Set<String>()
            for (address, name) in own {
                ownNames.insert(ContactIndex.normalized(address))
                ownNames.insert(ContactIndex.normalized(String(address.prefix { $0 != "@" })))
                if !ContactIndex.normalized(name).isEmpty { ownNames.insert(ContactIndex.normalized(name)) }
            }
            let known = Set(hits.map { $0.address.lowercased() })
            for (address, name) in own.sorted(by: { $0.key < $1.key })
            where !known.contains(address) && ContactIndex.matches(terms, words: ContactIndex.words(name + " " + address)) {
                hits.append(ContactSuggestion(address: address, name: name, sentCount: 0, receivedCount: 0,
                                              lastSeen: Date(timeIntervalSince1970: 0)))
            }

            let ranked: [(tier: Int, score: Double, hit: ContactSuggestion)] = hits.compactMap { hit in
                let address = hit.address.lowercased()
                let isOwn = own[address] != nil
                let impersonates = !isOwn && hit.sentCount == 0 && ownNames.contains(ContactIndex.normalized(hit.name))
                if impersonates && hit.receivedCount <= 1 { return nil }
                let tier = impersonates ? 2 : (isOwn || hit.sentCount > 0) ? 0 : 1
                let addressMatch = ContactIndex.matches(terms, words: ContactIndex.words(address))
                let age = max(0, now.timeIntervalSince(hit.lastSeen)) / 2_592_000
                let recency = isOwn && hit.sentCount == 0 ? 1 : 1 / (1 + age)
                let score = Double(hit.sentCount * 10 + hit.receivedCount + 1 + (isOwn ? 10 : 0)) * recency * (addressMatch ? 4 : 1)
                return (tier, score, hit)
            }
            return ranked.sorted {
                $0.tier != $1.tier ? $0.tier < $1.tier
                    : $0.score != $1.score ? $0.score > $1.score
                    : $0.hit.lastSeen != $1.hit.lastSeen ? $0.hit.lastSeen > $1.hit.lastSeen
                    : $0.hit.address < $1.hit.address
            }.prefix(limit).map(\.hit)
        }
    }
}

/// Keeps the contact table current as mail arrives. Runs inside the upsert transaction.
enum ContactIndex {
    /// Automated senders nobody wants suggested.
    static let excludedPatterns = ["noreply", "no-reply", "donotreply", "do-not-reply", "mailer-daemon"]

    /// Counts a newly stored message: its sender if someone else wrote it, its recipients if I did.
    static func record(_ db: Database, message: Message) throws {
        guard !message.isDraft else { return }
        let date = message.internalDate.timeIntervalSince1970
        if message.isFromMe {
            for recipient in message.toRecipients + message.ccRecipients + message.bccRecipients {
                try bump(db, account: message.accountId, address: recipient.address, name: recipient.name, sent: 1, received: 0, at: date)
            }
        } else if let from = message.fromAddress {
            try bump(db, account: message.accountId, address: from, name: message.fromName, sent: 0, received: 1, at: date)
        }
    }

    private static func bump(_ db: Database, account: AccountID, address: String, name: String?,
                             sent: Int, received: Int, at date: Double) throws {
        let key = address.trimmingCharacters(in: .whitespaces).lowercased()
        guard isSuggestible(key) else { return }
        try db.cachedStatement(sql: """
            INSERT INTO contact (accountId, address, name, sentCount, receivedCount, lastSeen) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT (accountId, address) DO UPDATE SET
                sentCount = sentCount + excluded.sentCount,
                receivedCount = receivedCount + excluded.receivedCount,
                name = CASE WHEN excluded.name != '' AND (excluded.lastSeen >= lastSeen OR name = '') THEN excluded.name ELSE name END,
                lastSeen = MAX(lastSeen, excluded.lastSeen)
            """).execute(arguments: [account, key, name ?? "", sent, received, date])
    }

    static func isSuggestible(_ address: String) -> Bool {
        guard let at = address.firstIndex(of: "@"), at != address.startIndex, address.index(after: at) != address.endIndex else { return false }
        return !excludedPatterns.contains { address.contains($0) }
    }

    /// `"jo"* "acme"*` for "Jo acme": every term must prefix-match a word of the name or address.
    static func matchExpression(_ text: String) -> String? {
        let terms = terms(text).map { "\"\($0)\"*" }
        return terms.isEmpty ? nil : terms.joined(separator: " ")
    }

    /// The lower-cased letter/digit runs of the query (at most six), as FTS sees them.
    static func terms(_ text: String) -> [String] {
        Array(words(text).prefix(6))
    }

    static func words(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
    }

    /// Every term prefixes some word.
    static func matches(_ terms: [String], words: [String]) -> Bool {
        !terms.isEmpty && terms.allSatisfy { term in words.contains { $0.hasPrefix(term) } }
    }

    /// Letters and digits only, lower-cased: "Vishnu P.B." and "vishnupb" compare equal.
    static func normalized(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}

// MARK: - Diagnostics

extension CentralStore {
    /// Tables holding per-account rows.
    public static let accountScopedTables = [
        "account", "folder", "conversation", "message", "conversationFolder", "attachment", "draft", "syncState",
        "sendIdentity", "contact",
    ]

    /// How many rows each account-scoped table holds for `accountID`, plus full-text rows
    /// left without their message or contact (`message_fts:orphans`, `contact_fts:orphans`).
    /// Lets account removal be verified rather than assumed.
    public func localRowCounts(accountID: AccountID) async throws -> [String: Int] {
        try await dbPool.read { db in
            var result: [String: Int] = [:]
            for table in Self.accountScopedTables {
                let column = table == "account" ? "id" : "accountId"
                result[table] = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE \(column) = ?", arguments: [accountID]) ?? 0
            }
            result["messageFolder"] = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM messageFolder mf JOIN folder f ON f.id = mf.folderId WHERE f.accountId = ?
                """, arguments: [accountID]) ?? 0
            result["message_fts:orphans"] = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM message_fts WHERE rowid NOT IN (SELECT id FROM message)
                """) ?? 0
            result["contact_fts:orphans"] = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM contact_fts WHERE rowid NOT IN (SELECT id FROM contact)
                """) ?? 0
            return result
        }
    }
}
