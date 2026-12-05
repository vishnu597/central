@_exported import CentralAuth
@_exported import CentralCore
import Foundation

public struct GraphProfile: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String?
    public let mail: String?
    public let userPrincipalName: String?
}

public enum WellKnownFolder: String, Codable, Sendable, CaseIterable {
    case inbox, drafts, sentitems, deleteditems, archive, junkemail, outbox, conversationhistory
    case msgfolderroot, recoverableitemsdeletions, clutter, conflicts, localfailures, serverfailures, syncissues
}

public struct GraphFolder: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String?
    public let parentFolderId: String?
    public let childFolderCount: Int?
    public let totalItemCount: Int?
    public let unreadItemCount: Int?
    public let isHidden: Bool?
}

public struct GraphCategory: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String
    public let color: String?
}

public struct GraphRecipient: Codable, Sendable, Equatable {
    public var emailAddress: EmailAddress
    public init(_ address: String, name: String? = nil) { emailAddress = .init(address: address, name: name) }

    /// Graph omits `address` for some recipients (seen live in Junk Email: a To entry with only a
    /// display name). One such recipient must not fail the whole delta page, so decode it as an
    /// empty address and let the mapping drop or display it.
    public init(from decoder: any Decoder) throws {
        let outer = try decoder.container(keyedBy: CodingKeys.self)
        let inner = try outer.nestedContainer(keyedBy: AddressKeys.self, forKey: .emailAddress)
        emailAddress = .init(address: try inner.decodeIfPresent(String.self, forKey: .address) ?? "",
                             name: try inner.decodeIfPresent(String.self, forKey: .name))
    }
    enum CodingKeys: String, CodingKey { case emailAddress }
    enum AddressKeys: String, CodingKey { case address, name }
}

public enum BodyFormat: String, Codable, Sendable { case html, text }
public struct GraphBody: Codable, Sendable, Equatable {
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
public struct GraphFlag: Codable, Sendable, Equatable {
    public var flagStatus: FlagStatus
    public init(_ status: FlagStatus) { flagStatus = status }
}

/// Optional fields are deliberately preserved: delta responses can be partial patches.
/// Merge non-nil fields into cached rows rather than treating omitted fields as empty values.
public struct GraphMessage: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var conversationId: String?
    public var parentFolderId: String?
    public var subject: String?
    public var bodyPreview: String?
    public var from: GraphRecipient?
    public var sender: GraphRecipient?
    public var toRecipients: [GraphRecipient]?
    public var ccRecipients: [GraphRecipient]?
    public var bccRecipients: [GraphRecipient]?
    public var replyTo: [GraphRecipient]?
    public var receivedDateTime: Date?
    public var sentDateTime: Date?
    public var lastModifiedDateTime: Date?
    public var isRead: Bool?
    public var isDraft: Bool?
    public var hasAttachments: Bool?
    public var categories: [String]?
    public var flag: GraphFlag?
    public var body: GraphBody?
    public var uniqueBody: GraphBody?
    public var internetMessageId: String?
    public var internetMessageHeaders: [MessageHeader]?
    public var changeKey: String?

    public init(id: String, conversationId: String? = nil, subject: String? = nil) {
        self.id = id; self.conversationId = conversationId; self.subject = subject
    }
}

public struct GraphConversation: Sendable, Equatable, Identifiable {
    public let id: String
    public let messages: [GraphMessage]
    /// Group only the loaded slice; a Graph conversation may span folders and unloaded history.
    public static func group(_ messages: [GraphMessage]) -> [GraphConversation] {
        Dictionary(grouping: messages, by: { $0.conversationId ?? $0.id }).map { key, values in
            Self(id: key, messages: values.sorted { ($0.receivedDateTime ?? .distantPast) < ($1.receivedDateTime ?? .distantPast) })
        }.sorted {
            let a = $0.messages.last?.receivedDateTime ?? .distantPast
            let b = $1.messages.last?.receivedDateTime ?? .distantPast
            return a == b ? $0.id < $1.id : a > b
        }
    }
}

public struct GraphPage<Element: Codable & Sendable>: Codable, Sendable {
    public let value: [Element]
    public let nextLink: URL?
    public let deltaLink: URL?
    enum CodingKeys: String, CodingKey { case value; case nextLink = "@odata.nextLink"; case deltaLink = "@odata.deltaLink" }
}

public struct GraphMessageChange: Codable, Sendable, Equatable {
    public let message: GraphMessage
    public let removed: Removal?
    public struct Removal: Codable, Sendable, Equatable { public let reason: String? }
    public var id: String { message.id }
    enum CodingKeys: String, CodingKey { case removed = "@removed" }
    public init(from decoder: any Decoder) throws {
        message = try GraphMessage(from: decoder)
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
    public var body: GraphBody?
    public var toRecipients: [GraphRecipient]?
    public var ccRecipients: [GraphRecipient]?
    public var bccRecipients: [GraphRecipient]?
    public init(subject: String? = nil, body: GraphBody? = nil, to: [GraphRecipient]? = nil,
                cc: [GraphRecipient]? = nil, bcc: [GraphRecipient]? = nil) {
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
public protocol GraphMailAPI: Sendable {
    func profile() async throws -> GraphProfile
    func folders(recursive: Bool) async throws -> [GraphFolder]
    func messages(folderID: String, pageSize: Int, continuation: URL?) async throws -> GraphPage<GraphMessage>
    func message(id: String, format: BodyFormat) async throws -> GraphMessage
    func mutate(messageID: String, mutation: MessageMutation) async throws -> GraphMessage?
    func sync(folderID: String, checkpoint: GraphSyncCheckpoint?, onEvent: @Sendable (GraphSyncEvent) async throws -> Void) async throws
    func createDraft(_ content: DraftContent, correlationID: String) async throws -> GraphMessage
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
