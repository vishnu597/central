import Foundation

/// Implement with CentralAuth. Implementations serialize refreshes and never expose refresh tokens here.
public protocol AccessTokenProviding: Sendable {
    func accessToken(forceRefresh: Bool) async throws -> String
}

public struct ReauthenticationRequired: Error, Sendable, Equatable {
    public let reason: String
    public init(reason: String = "Interactive Microsoft sign-in is required") { self.reason = reason }
}

public struct MailProfile: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String?
    public let mail: String?
    public let userPrincipalName: String?
}

public enum WellKnownFolder: String, Codable, Sendable, CaseIterable {
    case inbox, drafts, sentitems, deleteditems, archive, junkemail, outbox, conversationhistory
    case msgfolderroot, recoverableitemsdeletions, clutter, conflicts, localfailures, serverfailures, syncissues
}

public struct MailFolder: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String?
    public let parentFolderId: String?
    public let childFolderCount: Int?
    public let totalItemCount: Int?
    public let unreadItemCount: Int?
    public let isHidden: Bool?
}

public struct MailCategory: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String
    public let color: String?
}

public struct MailAddress: Codable, Sendable, Equatable {
    public var name: String?
    public var address: String
    public init(address: String, name: String? = nil) { self.address = address; self.name = name }
}

public struct MailRecipient: Codable, Sendable, Equatable {
    public var emailAddress: MailAddress
    public init(_ address: String, name: String? = nil) { emailAddress = .init(address: address, name: name) }
}

public enum BodyFormat: String, Codable, Sendable { case html, text }
public struct MailBody: Codable, Sendable, Equatable {
    public var contentType: BodyFormat
    public var content: String
    public init(_ content: String, format: BodyFormat = .html) { self.content = content; contentType = format }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try c.decode(String.self, forKey: .contentType)
        guard let format = BodyFormat(rawValue: raw.lowercased()) else {
            throw DecodingError.dataCorruptedError(forKey: .contentType, in: c, debugDescription: "Unknown body format")
        }
        contentType = format; content = try c.decode(String.self, forKey: .content)
    }
}

public enum FlagStatus: String, Codable, Sendable { case notFlagged, complete, flagged }
public struct MailFlag: Codable, Sendable, Equatable {
    public var flagStatus: FlagStatus
    public init(_ status: FlagStatus) { flagStatus = status }
}
public struct MailHeader: Codable, Sendable, Equatable {
    public var name: String
    public var value: String
    public init(name: String, value: String) { self.name = name; self.value = value }
}

/// Optional fields are deliberately preserved: delta responses can be partial patches.
/// Merge non-nil fields into cached rows rather than treating omitted fields as empty values.
public struct MailMessage: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var conversationId: String?
    public var parentFolderId: String?
    public var subject: String?
    public var bodyPreview: String?
    public var from: MailRecipient?
    public var sender: MailRecipient?
    public var toRecipients: [MailRecipient]?
    public var ccRecipients: [MailRecipient]?
    public var bccRecipients: [MailRecipient]?
    public var replyTo: [MailRecipient]?
    public var receivedDateTime: Date?
    public var sentDateTime: Date?
    public var lastModifiedDateTime: Date?
    public var isRead: Bool?
    public var isDraft: Bool?
    public var hasAttachments: Bool?
    public var categories: [String]?
    public var flag: MailFlag?
    public var body: MailBody?
    public var uniqueBody: MailBody?
    public var internetMessageId: String?
    public var internetMessageHeaders: [MailHeader]?
    public var changeKey: String?

    public init(id: String, conversationId: String? = nil, subject: String? = nil) {
        self.id = id; self.conversationId = conversationId; self.subject = subject
    }
}

public struct MailConversation: Sendable, Equatable, Identifiable {
    public let id: String
    public let messages: [MailMessage]
    /// Group only the loaded slice; a Graph conversation may span folders and unloaded history.
    public static func group(_ messages: [MailMessage]) -> [MailConversation] {
        Dictionary(grouping: messages, by: { $0.conversationId ?? $0.id }).map { key, values in
            Self(id: key, messages: values.sorted { ($0.receivedDateTime ?? .distantPast) < ($1.receivedDateTime ?? .distantPast) })
        }.sorted {
            let a = $0.messages.last?.receivedDateTime ?? .distantPast
            let b = $1.messages.last?.receivedDateTime ?? .distantPast
            return a == b ? $0.id < $1.id : a > b
        }
    }
}

public struct MailPage<Element: Codable & Sendable>: Codable, Sendable {
    public let value: [Element]
    public let nextLink: URL?
    public let deltaLink: URL?
    enum CodingKeys: String, CodingKey { case value; case nextLink = "@odata.nextLink"; case deltaLink = "@odata.deltaLink" }
}

public struct MessageChange: Codable, Sendable, Equatable {
    public let message: MailMessage
    public let removed: Removal?
    public struct Removal: Codable, Sendable, Equatable { public let reason: String? }
    public var id: String { message.id }
    enum CodingKeys: String, CodingKey { case removed = "@removed" }
    public init(from decoder: any Decoder) throws {
        message = try MailMessage(from: decoder)
        removed = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Removal.self, forKey: .removed)
    }
    public func encode(to encoder: any Encoder) throws {
        try message.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(removed, forKey: .removed)
    }
}

public struct DraftContent: Codable, Sendable, Equatable {
    public var subject: String?
    public var body: MailBody?
    public var toRecipients: [MailRecipient]?
    public var ccRecipients: [MailRecipient]?
    public var bccRecipients: [MailRecipient]?
    public init(subject: String? = nil, body: MailBody? = nil, to: [MailRecipient]? = nil,
                cc: [MailRecipient]? = nil, bcc: [MailRecipient]? = nil) {
        self.subject = subject; self.body = body; toRecipients = to; ccRecipients = cc; bccRecipients = bcc
    }
}

public enum MessageMutation: Sendable, Equatable {
    case read(Bool), flag(FlagStatus), categories([String])
    case move(to: String), copy(to: String), softDelete, permanentDelete
    /// Supply the cached original folder, or inbox if it no longer exists. Only valid for Deleted Items.
    case restore(to: String)
}

/// Provider-neutral integration boundary; folder/account persistence and optimistic queues belong to the host.
public protocol MailProvider: Sendable {
    func profile() async throws -> MailProfile
    func folders(recursive: Bool) async throws -> [MailFolder]
    func messages(folderID: String, pageSize: Int, continuation: URL?) async throws -> MailPage<MailMessage>
    func message(id: String, format: BodyFormat) async throws -> MailMessage
    func mutate(messageID: String, mutation: MessageMutation) async throws -> MailMessage?
    func sync(folderID: String, checkpoint: SyncCheckpoint?, onEvent: @Sendable (SyncEvent) async throws -> Void) async throws
    func createDraft(_ content: DraftContent, correlationID: String) async throws -> MailMessage
    func send(operationID: String, ledger: any SendLedger) async throws -> SendOutcome
}

/// Small JSON value for extensible Graph item attachments and batch payloads; no untyped Any crosses actors.
public enum JSONValue: Codable, Sendable, Equatable {
    case object([String: JSONValue]), array([JSONValue]), string(String), number(Double), bool(Bool), null
    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    public subscript(key: String) -> JSONValue? { if case .object(let v) = self { v[key] } else { nil } }
    public var string: String? { if case .string(let v) = self { v } else { nil } }
}

enum Wire {
    static func encoder() -> JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }
    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let raw = try c.decode(String.self)
            guard let date = date(raw) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Invalid ISO8601 timestamp")
            }
            return date
        }
        return d
    }
    static func date(_ raw: String) -> Date? {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let value = f.date(from: raw) { return value }
        f.formatOptions = [.withInternetDateTime]; return f.date(from: raw)
    }
    static func json<T: Encodable>(_ value: T) throws -> JSONValue {
        try decoder().decode(JSONValue.self, from: encoder().encode(value))
    }
}
