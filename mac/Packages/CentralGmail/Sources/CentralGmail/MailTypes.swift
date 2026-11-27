import Foundation

public enum MessageFormat: String, Codable, Sendable { case minimal, metadata, full, raw }

public struct MailProfile: Codable, Sendable, Equatable {
    public let emailAddress: String
    public let messagesTotal: Int?
    public let threadsTotal: Int?
    public let historyID: String
    enum CodingKeys: String, CodingKey { case emailAddress, messagesTotal, threadsTotal; case historyID = "historyId" }
}

public struct MailLabel: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let type: String?
    public let messageListVisibility: String?
    public let labelListVisibility: String?
    public let messagesTotal: Int?
    public let messagesUnread: Int?
}

public struct MailHeader: Codable, Sendable, Equatable {
    public var name: String
    public var value: String
    public init(name: String, value: String) { self.name = name; self.value = value }
}

public struct MIMEBody: Codable, Sendable, Equatable {
    public let attachmentID: String?
    public let size: Int?
    public let data: String?
    enum CodingKeys: String, CodingKey { case size, data; case attachmentID = "attachmentId" }
}

public struct MIMEPart: Codable, Sendable, Equatable {
    public let partID: String?
    public let mimeType: String?
    public let filename: String?
    public let headers: [MailHeader]?
    public let body: MIMEBody?
    public let parts: [MIMEPart]?
    enum CodingKeys: String, CodingKey { case mimeType, filename, headers, body, parts; case partID = "partId" }
    public func header(_ name: String) -> String? { headers?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value }
}

/// Lists contain only IDs; call getMessage before using payload fields.
public struct MailMessage: Codable, Sendable, Equatable {
    public let id: String
    public let threadID: String?
    public let labelIDs: [String]?
    public let snippet: String?
    public let historyID: String?
    public let internalDate: String?
    public let sizeEstimate: Int?
    public let payload: MIMEPart?
    public let raw: String?
    enum CodingKeys: String, CodingKey {
        case id, snippet, internalDate, sizeEstimate, payload, raw
        case threadID = "threadId", labelIDs = "labelIds", historyID = "historyId"
    }
    public var receivedAt: Date? { internalDate.flatMap(Double.init).map { Date(timeIntervalSince1970: $0 / 1000) } }
}

public struct MailThread: Codable, Sendable, Equatable {
    public let id: String
    public let snippet: String?
    public let historyID: String?
    public let messages: [MailMessage]?
    enum CodingKeys: String, CodingKey { case id, snippet, messages; case historyID = "historyId" }
}

public struct MailPage<Item: Codable & Sendable>: Codable, Sendable {
    public let items: [Item]
    public let nextPageToken: String?
    public let estimatedTotal: Int?
    public init(items: [Item], nextPageToken: String?, estimatedTotal: Int?) {
        self.items = items; self.nextPageToken = nextPageToken; self.estimatedTotal = estimatedTotal
    }
}

public struct MailDraft: Codable, Sendable, Equatable {
    public let id: String
    public let message: MailMessage
}

public struct LabelMutation: Codable, Sendable, Equatable {
    public var addLabelIDs: [String]
    public var removeLabelIDs: [String]
    public init(add: [String] = [], remove: [String] = []) { addLabelIDs = add; removeLabelIDs = remove }
    enum CodingKeys: String, CodingKey { case addLabelIDs = "addLabelIds", removeLabelIDs = "removeLabelIds" }
    public static func read(_ read: Bool) -> Self { read ? .init(remove: ["UNREAD"]) : .init(add: ["UNREAD"]) }
    public static func starred(_ starred: Bool) -> Self { starred ? .init(add: ["STARRED"]) : .init(remove: ["STARRED"]) }
    public static var archive: Self { .init(remove: ["INBOX"]) }
}

public enum GmailError: Error, Sendable, Equatable {
    case invalidArgument(String)
    case invalidResponse
    case http(status: Int, message: String?, retryAfter: TimeInterval?)
    case historyExpired
    /// Gmail has no idempotency key. Reconcile the persisted Message-ID before any user-approved retry.
    case deliveryUncertain(messageID: String, status: Int?)
}

/// DTOs do not depend on the local database or operation queue.
public protocol MailProvider: Sendable {
    var accountID: String { get }
    func profile() async throws -> MailProfile
    func labels() async throws -> [MailLabel]
    func listMessages(query: String?, labelIDs: [String], pageToken: String?, pageSize: Int, includeSpamTrash: Bool) async throws -> MailPage<MailMessage>
    func getMessage(id: String, format: MessageFormat) async throws -> MailMessage
    func listThreads(query: String?, labelIDs: [String], pageToken: String?, pageSize: Int, includeSpamTrash: Bool) async throws -> MailPage<MailThread>
    func getThread(id: String, format: MessageFormat) async throws -> MailThread
    func attachment(messageID: String, attachmentID: String) async throws -> Data
    func modifyMessage(id: String, mutation: LabelMutation) async throws -> MailMessage
    func batchModify(ids: [String], mutation: LabelMutation) async throws
    func trashMessage(id: String) async throws -> MailMessage
    func untrashMessage(id: String) async throws -> MailMessage
    func createDraft(_ message: RFC5322Message, threadID: String?) async throws -> MailDraft
    func updateDraft(id: String, message: RFC5322Message, threadID: String?) async throws -> MailDraft
    func sendDraft(id: String, messageID: String) async throws -> MailMessage
    func send(_ message: RFC5322Message, threadID: String?) async throws -> MailMessage
    func sync(from cursor: SyncCursor?, receive: @Sendable (MailSyncEvent) async throws -> Void) async throws
}

public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    public static func decode(_ value: String) throws -> Data {
        var value = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        value += String(repeating: "=", count: (4 - value.count % 4) % 4)
        guard let data = Data(base64Encoded: value) else { throw GmailError.invalidArgument("Invalid base64url data") }
        return data
    }
}
