import CentralCore
import Foundation
@testable import CentralStore

/// Fixed reference "now" so relative-date tests are deterministic.
let referenceNow = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01T00:00:00Z

func daysAgo(_ d: Double) -> Date { referenceNow.addingTimeInterval(-d * 86400) }

var utcCalendar: Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}

struct Fixture {
    let store: CentralStore
    let me: Account

    static func make(provider: ProviderKind = .gmail, email: String = "me@example.com") async throws -> Fixture {
        let store = try CentralStore.temporary()
        let me = try await store.addAccount(Account(provider: provider, emailAddress: email, displayName: "Me", aliases: ["me.alias@example.com"]))
        try await store.upsertFolders(Fixture.gmailFolders, accountID: me.id)
        return Fixture(store: store, me: me)
    }

    static let gmailFolders: [RemoteFolder] = [
        RemoteFolder(providerId: "INBOX", name: "Inbox", kind: .label, role: .inbox, isSystem: true),
        RemoteFolder(providerId: "SENT", name: "Sent", kind: .label, role: .sent, isSystem: true),
        RemoteFolder(providerId: "TRASH", name: "Trash", kind: .label, role: .trash, isSystem: true),
        RemoteFolder(providerId: "SPAM", name: "Spam", kind: .label, role: .spam, isSystem: true),
        RemoteFolder(providerId: "Label_1", name: "Projects", kind: .label),
        RemoteFolder(providerId: "Label_2", name: "Projects/Budget", kind: .label, parentProviderId: "Label_1"),
    ]

    func searchOptions(_ configure: (inout SearchOptions) -> Void = { _ in }) -> SearchOptions {
        var o = SearchOptions(now: referenceNow, calendar: utcCalendar)
        configure(&o)
        return o
    }
}

func msg(
    _ id: String, thread: String? = nil, from: EmailAddress, to: [EmailAddress] = [EmailAddress(name: "Me", address: "me@example.com")],
    cc: [EmailAddress] = [], subject: String, body: String, date: Date, read: Bool = false, starred: Bool = false,
    labels: [String] = ["INBOX"], attachments: [RemoteAttachment] = [], draft: Bool = false
) -> RemoteMessage {
    RemoteMessage(
        providerMessageId: id, providerThreadId: thread ?? "t-\(id)", rfc822MessageId: "<\(id)@mail>",
        from: from, to: to, cc: cc, subject: subject, snippet: String(body.prefix(80)), bodyText: body,
        internalDate: date, isRead: read, isStarred: starred, isDraft: draft, folderProviderIds: labels,
        attachments: attachments)
}

let alex = EmailAddress(name: "Alex Rivera", address: "alex.rivera@acme.com")
let sam = EmailAddress(name: "Sam Chen", address: "sam@globex.io")
let jordan = EmailAddress(name: "Jordan Lee", address: "jordan@recruit.co")
let meAddr = EmailAddress(name: "Me", address: "me@example.com")
