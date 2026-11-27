import CentralCore
import Foundation
import GRDB

/// Reply status derived deterministically from conversation data (never from a model).
/// Drafts are ignored; "me" is the account address plus its aliases.
public enum ReplyStatus: String, Sendable, Hashable {
    /// The last message is from someone else: the user owes a reply.
    case needsReply
    /// The user replied after the last inbound message: waiting on others.
    case replied
    /// Only the user's own messages: waiting on others to answer.
    case sentOnly
}

extension Conversation {
    /// nil when the conversation only contains drafts.
    public var replyStatus: ReplyStatus? {
        if lastMessageIsFromMe {
            return lastInboundDate == nil ? .sentOnly : .replied
        }
        return lastInboundDate == nil ? nil : .needsReply
    }

    /// The user has never sent a message in this conversation.
    public var userNeverReplied: Bool { lastOutboundDate == nil }
}

public enum ReplyStatusFilter: Sendable, Hashable {
    /// Last non-draft message is not from the user ("threads I haven't replied to").
    case needsReply
    /// Inbound mail the user has never answered at all.
    case neverReplied
    /// Last message is from the user (follow-up candidates).
    case awaitingOthers
}

extension CentralStore {
    /// Conversations by reply status, newest first, excluding trash and spam.
    ///
    /// - Parameters:
    ///   - role: restrict to a mailbox role (e.g. `.inbox`); nil = all mail.
    ///   - accountID: nil = all accounts.
    ///   - olderThan: only when the relevant last message (inbound for `needsReply`/`neverReplied`,
    ///     outbound for `awaitingOthers`) is older than this interval — follow-up reminders.
    public func conversations(
        replyStatus filter: ReplyStatusFilter, role: FolderRole? = nil, accountID: AccountID? = nil,
        olderThan: TimeInterval? = nil, now: Date = Date(), limit: Int = 100
    ) async throws -> [Conversation] {
        try await dbPool.read { db in
            var predicates: [String] = [
                "NOT EXISTS (SELECT 1 FROM conversationFolder x WHERE x.conversationId = c.id AND x.role IN ('trash', 'spam'))",
            ]
            var args: [any DatabaseValueConvertible] = []
            let dateColumn: String
            switch filter {
            case .needsReply:
                predicates.append("c.lastMessageIsFromMe = 0 AND c.lastInboundDate IS NOT NULL")
                dateColumn = "c.lastInboundDate"
            case .neverReplied:
                predicates.append("c.lastOutboundDate IS NULL AND c.lastInboundDate IS NOT NULL")
                dateColumn = "c.lastInboundDate"
            case .awaitingOthers:
                predicates.append("c.lastMessageIsFromMe = 1")
                dateColumn = "c.lastOutboundDate"
            }
            if let role {
                predicates.append("EXISTS (SELECT 1 FROM conversationFolder r WHERE r.conversationId = c.id AND r.role = ?)")
                args.append(role.rawValue)
            }
            if let accountID {
                predicates.append("c.accountId = ?")
                args.append(accountID)
            }
            if let olderThan {
                predicates.append("\(dateColumn) < ?")
                args.append(now.timeIntervalSince1970 - olderThan)
            }
            args.append(limit)
            return try Conversation.fetchAll(db, sql: """
                SELECT c.* FROM conversation c WHERE \(predicates.map { "(\($0))" }.joined(separator: " AND "))
                ORDER BY c.lastMessageDate DESC, c.id DESC LIMIT ?
                """, arguments: StatementArguments(args))
        }
    }

    public func replyStatus(conversationID: ConversationRowID) async throws -> ReplyStatus? {
        try await conversation(id: conversationID)?.replyStatus
    }
}
