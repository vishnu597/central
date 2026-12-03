import CentralMail
import CentralStore
import CentralSync
import Foundation
import UniformTypeIdentifiers

/// Pure translations between the store/sync model and the UI's view models.
enum MailboxMapping {
    /// Synthetic per-account mailboxes that are store queries rather than provider folders.
    static let allMailID = "ALL"
    static let flaggedID = "FLAGGED"
    /// Local snooze list (conversations archived on the provider until they come back).
    static let snoozedID = "SNOOZED"

    /// For the local Snoozed list: `.some(nil)` when unified, `.some(account)` for one account.
    /// `nil` for every other scope.
    static func snoozedAccount(_ scope: UIScope) -> AccountID?? {
        switch scope {
        case .unified(.snoozed): .some(nil)
        case .mailbox(let account, snoozedID): .some(account)
        default: nil
        }
    }

    // MARK: Scopes

    static func unifiedScope(_ role: MailboxRole) -> StoreScope? {
        switch role {
        case .inbox: .role(.inbox, account: nil)
        case .starred: .starredOrFlagged(account: nil)
        case .important: .role(.important, account: nil)
        case .sent: .role(.sent, account: nil)
        case .drafts: .role(.drafts, account: nil)
        case .archive: .archived(account: nil)
        case .spam: .role(.spam, account: nil)
        case .trash: .role(.trash, account: nil)
        case .snoozed, .scheduled, .label, .folder: nil // snoozed is its own store query; scheduled lives in the outbox
        }
    }

    static func syntheticScope(_ id: String, account: AccountID) -> StoreScope? {
        switch id {
        case allMailID: .allMail(account: account)
        case flaggedID: .starredOrFlagged(account: account)
        default: nil
        }
    }

    /// Folders whose membership the store doesn't track per message are queried by state.
    static func scope(for folder: Folder) -> StoreScope? {
        switch folder.role {
        case .starred: .starredOrFlagged(account: folder.accountId)
        case .allMail: .allMail(account: folder.accountId)
        default: folder.id.map { .folder($0) }
        }
    }

    // MARK: Mailboxes

    /// Gmail system labels that aren't mailboxes a person browses.
    private static let hiddenGmailLabels: Set<String> = ["UNREAD", "CHAT", "STARRED", "IMPORTANT", "DRAFT"]

    static func mailboxes(account: Account, folders: [Folder], unread: [FolderRowID: Int]) -> [Mailbox] {
        var result: [Mailbox] = []
        let byID = Dictionary(folders.compactMap { f in f.id.map { ($0, f) } }, uniquingKeysWith: { a, _ in a })
        func depth(_ folder: Folder) -> Int {
            var d = 0
            var parent = folder.parentId
            while let p = parent, let f = byID[p], d < 8 { d += 1; parent = f.parentId }
            if account.provider == .gmail { d = max(d, folder.name.split(separator: "/").count - 1) }
            return d
        }
        for folder in folders {
            if account.provider == .gmail {
                if folder.providerId.hasPrefix("CATEGORY_") || hiddenGmailLabels.contains(folder.providerId) { continue }
            }
            let role = mailboxRole(folder)
            let name = account.provider == .gmail && folder.kind == .label && !folder.isSystem
                ? String(folder.name.split(separator: "/").last ?? Substring(folder.name)) : displayName(folder)
            result.append(Mailbox(id: folder.providerId, accountID: account.id, name: name, role: role,
                                  unreadCount: folder.id.flatMap { unread[$0] } ?? 0, depth: (role == .label || role == .folder) ? depth(folder) : 0))
        }
        // Starred/flagged and Gmail's All Mail are views, not folders the provider lists.
        if !result.contains(where: { $0.role == .starred }) {
            result.append(Mailbox(id: flaggedID, accountID: account.id, name: account.provider == .gmail ? "Starred" : "Flagged", role: .starred))
        }
        if account.provider == .gmail && !result.contains(where: { $0.role == .archive }) {
            result.append(Mailbox(id: allMailID, accountID: account.id, name: "All Mail", role: .archive))
        }
        result.append(Mailbox(id: snoozedID, accountID: account.id, name: "Snoozed", role: .snoozed))
        let order: [MailboxRole] = [.inbox, .starred, .important, .snoozed, .sent, .drafts, .archive, .spam, .trash, .folder, .label]
        return result.sorted { a, b in
            let (ia, ib) = (order.firstIndex(of: a.role) ?? 99, order.firstIndex(of: b.role) ?? 99)
            return ia != ib ? ia < ib : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    static func mailboxRole(_ folder: Folder) -> MailboxRole {
        switch folder.role {
        case .inbox: .inbox
        case .sent: .sent
        case .drafts: .drafts
        case .trash: .trash
        case .spam: .spam
        case .archive, .allMail: .archive
        case .starred: .starred
        case .important: .important
        case nil: folder.kind == .label ? .label : .folder
        }
    }

    private static func displayName(_ folder: Folder) -> String {
        switch folder.role {
        case .inbox: "Inbox"
        case .sent: "Sent"
        case .drafts: "Drafts"
        case .trash: folder.name.uppercased() == folder.name ? "Trash" : folder.name
        case .spam: folder.name.uppercased() == folder.name ? "Spam" : folder.name
        case .important: "Important"
        case .starred: "Starred"
        default: folder.name
        }
    }

    // MARK: Conversations

    static func summary(_ row: Conversation, folders: [Folder], provider: ProviderKind, snoozedUntil: Date? = nil) -> ConversationSummary {
        let key = ConversationKey(account: row.accountId, conversation: ConversationID(row.providerThreadId))
        let labels = folders.filter { $0.kind == .label && $0.role == nil && !$0.isSystem }.map(\.providerId)
        var participants = row.participants.map { Person(name: $0.name ?? "", email: $0.address) }
        if let last = row.lastSender, let index = participants.firstIndex(where: { $0.email.lowercased() == last.address.lowercased() }), index != 0 {
            // The list shows the latest sender first.
            participants.insert(participants.remove(at: index), at: 0)
        }
        return ConversationSummary(
            id: key, accountID: row.accountId, subject: row.subject.isEmpty ? "(no subject)" : row.subject, snippet: row.snippet,
            participants: participants, date: row.lastMessageDate, messageCount: row.messageCount, isUnread: row.isUnread,
            isStarred: row.isStarred || row.isFlagged, hasAttachments: row.hasAttachments,
            mailboxIDs: Set(folders.map(\.providerId)), labelIDs: labels, userReplied: row.lastOutboundDate != nil,
            snoozedUntil: snoozedUntil)
    }

    // MARK: Actions

    static func action(_ action: MailAction) -> MailboxAction {
        switch action {
        case .archive: .move(.archive)
        case .unarchive, .restore: .move(.inbox)
        case .trash: .move(.trash)
        case .markSpam: .move(.spam)
        case .setStarred(let on): .setStarred(on)
        case .setUnread(let unread): .setRead(!unread)
        case .move(let mailbox): .move(.folder(FolderID(mailbox)))
        case .addLabel(let id): .addLabel(LabelID(id))
        case .removeLabel(let id): .removeLabel(LabelID(id))
        // Snooze is local; the provider sees an archive, and a move back to the inbox on return.
        case .snooze: .move(.archive)
        case .unsnooze: .move(.inbox)
        }
    }

    static func sendState(_ message: OutgoingMessage, isOnline: Bool, now: Date = Date()) -> UISendState {
        switch message.status {
        case .draft: return .queued
        case .queued:
            if message.isScheduled, let at = message.sendAt, at > now { return .scheduledLater(at: at) }
            if let at = message.sendAt, at > now { return .scheduled(until: at) }
            return isOnline ? .sending : .queued
        case .sending: return .sending
        case .sent: return .sent
        case .failed: return .failed(reason: message.failureReason ?? message.lastError ?? "The message couldn't be sent.")
        case .discarded: return .failed(reason: "Discarded")
        }
    }

    static func draftSyncState(_ message: OutgoingMessage) -> DraftSyncState {
        guard let sync = message.serverDraft else { return .savedLocally }
        switch sync.status {
        case .pending: return .savedLocally
        case .syncing: return .syncing
        case .synced: return message.hasUnsyncedEdits ? .savedLocally : .synced
        case .failed: return .failed(reason: sync.lastError ?? "The server didn't accept the draft.")
        }
    }

    // MARK: Search

    /// The UI's token query, in the store's Gmail-like query syntax.
    static func queryString(_ query: UISearchQuery) -> String {
        var parts = query.tokens.map { token -> String in
            let value = token.value.contains(" ") ? "\"\(token.value)\"" : token.value
            return "\(token.key.rawValue):\(value)"
        }
        let text = asYouTypeText(query.text.trimmingCharacters(in: .whitespaces), hasTokens: !parts.isEmpty)
        if !text.isEmpty { parts.append(text) }
        return parts.joined(separator: " ")
    }

    /// Drops a trailing one-character word while the user is still typing it ("contract r"),
    /// as long as something else constrains the search. FTS5 has no one-letter prefix index,
    /// so `r*` expands to every term starting with r. It costs more than the rest of the
    /// query (≈2× on 100k messages) and barely narrows the results; the next keystroke
    /// brings the word back as an indexed prefix.
    static func asYouTypeText(_ text: String, hasTokens: Bool) -> String {
        guard !text.contains("\"") else { return text }
        var words = text.split(separator: " ", omittingEmptySubsequences: true)
        guard let last = words.last, last.count == 1, last.allSatisfy({ $0.isLetter || $0.isNumber }),
              words.count > 1 || hasTokens else { return text }
        words.removeLast()
        // A dangling OR/AND would make the query invalid.
        while let tail = words.last, ["OR", "AND"].contains(tail) { words.removeLast() }
        return words.joined(separator: " ")
    }

    // MARK: Bodies

    static func hasRemoteContent(_ html: String) -> Bool {
        html.range(of: #"(src|background)\s*=\s*["']?https?:"#, options: [.regularExpression, .caseInsensitive]) != nil
            || html.range(of: #"url\(\s*["']?https?:"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Newsletter-style layout (tables, fixed widths) — the reader shows these on their own canvas.
    static func isDesigned(_ html: String) -> Bool {
        let lower = html.lowercased()
        return lower.contains("<table") && (lower.contains("width=") || lower.contains("bgcolor") || lower.contains("background"))
    }

    static func mimeType(for url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }
}
