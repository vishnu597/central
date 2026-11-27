import Foundation

public struct GraphMailProvider: GraphMailAPI, Sendable {
    let transport: GraphTransport
    let sendCoordinator: SendCoordinator
    public static let summaryFields = "id,conversationId,parentFolderId,subject,bodyPreview,from,sender,toRecipients,ccRecipients,receivedDateTime,sentDateTime,lastModifiedDateTime,isRead,isDraft,hasAttachments,categories,flag,internetMessageId,changeKey"
    public static let detailFields = summaryFields + ",body,uniqueBody,replyTo,bccRecipients,internetMessageHeaders"
    public static let correlationHeader = "x-central-operation-id"

    public init(accountID: AccountID, tokens: any AccessTokenProvider, session: URLSession = .shared,
                baseURL: URL = URL(string: "https://graph.microsoft.com/v1.0")!, retry: GraphRetryPolicy = .init()) throws {
        transport = try .init(baseURL: baseURL, accountID: accountID, tokens: tokens, session: session, retry: retry)
        sendCoordinator = SendCoordinator()
    }
    func get<T: Decodable>(_ type: T.Type, path: String, query: [URLQueryItem] = [],
                           headers: [String: String] = [:], continuation: URL? = nil) async throws -> T {
        let url = try continuation ?? transport.url(path, query: query)
        return try Wire.decoder().decode(type, from: await transport.request(url, headers: headers).data)
    }
    func post<T: Decodable>(_ type: T.Type, path: String, body: JSONValue = .object([:]),
                            safety: RetrySafety = .never) async throws -> T {
        try Wire.decoder().decode(type, from: await transport.request(transport.url(path), method: "POST",
                                body: Wire.encoder().encode(body), safety: safety).data)
    }
    public func profile() async throws -> GraphProfile {
        try await get(GraphProfile.self, path: "me", query: [.init(name: "$select", value: "id,displayName,mail,userPrincipalName")])
    }
    public func folder(_ folder: WellKnownFolder) async throws -> GraphFolder { try await self.folder(id: folder.rawValue) }
    public func folder(id: String) async throws -> GraphFolder {
        try await get(GraphFolder.self, path: "me/mailFolders/\(GraphTransport.segment(id))")
    }
    public func folders(recursive: Bool = true) async throws -> [GraphFolder] {
        var result: [GraphFolder] = []; var parents: [String?] = [nil]; var visited = Set<String>()
        while !parents.isEmpty {
            try Task.checkCancellation()
            let parent = parents.removeLast()
            let path = parent.map { "me/mailFolders/\(GraphTransport.segment($0))/childFolders" } ?? "me/mailFolders"
            var next: URL?; var seen = Set<URL>()
            repeat {
                let page = try await get(GraphPage<GraphFolder>.self, path: path,
                                         query: [.init(name: "includeHiddenFolders", value: "true"), .init(name: "$top", value: "100")], continuation: next)
                for folder in page.value where visited.insert(folder.id).inserted {
                    result.append(folder)
                    if recursive && (folder.childFolderCount ?? 0) > 0 { parents.append(folder.id) }
                }
                next = page.nextLink
                if let next, !seen.insert(next).inserted { throw OutlookError.invalidResponse("Folder paging loop") }
            } while next != nil
        }
        return result
    }
    /// Categories require MailboxSettings.Read in addition to the mail scopes (see README).
    public func categories() async throws -> [GraphCategory] {
        var values: [GraphCategory] = []; var next: URL?; var seen = Set<URL>()
        repeat {
            let page = try await get(GraphPage<GraphCategory>.self, path: "me/outlook/masterCategories", continuation: next)
            values += page.value; next = page.nextLink
            if let next, !seen.insert(next).inserted { throw OutlookError.invalidResponse("Category paging loop") }
        } while next != nil
        return values
    }
    public func messages(folderID: String = WellKnownFolder.inbox.rawValue, pageSize: Int = 50,
                         continuation: URL? = nil) async throws -> GraphPage<GraphMessage> {
        guard (1...1000).contains(pageSize) else { throw OutlookError.invalidArgument("pageSize must be 1...1000") }
        return try await get(GraphPage<GraphMessage>.self, path: "me/mailFolders/\(GraphTransport.segment(folderID))/messages",
                             query: [.init(name: "$select", value: Self.summaryFields), .init(name: "$top", value: String(pageSize)),
                                     .init(name: "$orderby", value: "receivedDateTime desc")], continuation: continuation)
    }
    public func message(id: String, format: BodyFormat = .html) async throws -> GraphMessage {
        try await get(GraphMessage.self, path: "me/messages/\(GraphTransport.segment(id))",
                      query: [.init(name: "$select", value: Self.detailFields)],
                      headers: ["Prefer": "IdType=\"ImmutableId\", outlook.body-content-type=\"\(format.rawValue)\""])
    }
    public func conversation(id: String, continuation: URL? = nil, pageSize: Int = 50) async throws -> GraphPage<GraphMessage> {
        guard (1...1000).contains(pageSize) else { throw OutlookError.invalidArgument("pageSize must be 1...1000") }
        return try await get(GraphPage<GraphMessage>.self, path: "me/messages", query: [
            .init(name: "$select", value: Self.summaryFields), .init(name: "$top", value: String(pageSize)),
            .init(name: "$filter", value: "conversationId eq '\(id.replacingOccurrences(of: "'", with: "''"))'")
        ], continuation: continuation)
    }
    public func mutate(messageID: String, mutation: MessageMutation) async throws -> GraphMessage? {
        let action = try mutationRequest(messageID: messageID, mutation: mutation)
        let response = try await transport.request(transport.url(action.path), method: action.method,
                                                  body: action.body.map { try Wire.encoder().encode($0) }, safety: action.safety)
        return response.data.isEmpty ? nil : try Wire.decoder().decode(GraphMessage.self, from: response.data)
    }
    func mutationRequest(messageID: String, mutation: MessageMutation) throws -> MutationRequest {
        let path = "me/messages/\(GraphTransport.segment(messageID))"
        switch mutation {
        case .read(let value): return .init(path: path, method: "PATCH", body: .object(["isRead": .bool(value)]), safety: .idempotent)
        case .flag(let value): return .init(path: path, method: "PATCH", body: .object(["flag": .object(["flagStatus": .string(value.rawValue)])]), safety: .idempotent)
        case .categories(let values): return .init(path: path, method: "PATCH", body: .object(["categories": .array(values.map(JSONValue.string))]), safety: .idempotent)
        case .move(let destination), .copy(let destination), .restore(let destination):
            guard !destination.isEmpty else { throw OutlookError.invalidArgument("Destination folder is empty") }
            let verb: String
            if case .copy = mutation { verb = "copy" } else { verb = "move" }
            return .init(path: path + "/" + verb, method: "POST", body: .object(["destinationId": .string(destination)]), safety: .never)
        case .softDelete:
            // Explicit move preserves a reversible Deleted Items operation even if already in trash.
            return .init(path: path + "/move", method: "POST", body: .object(["destinationId": .string("deleteditems")]), safety: .never)
        case .permanentDelete: return .init(path: path + "/permanentDelete", method: "POST", body: nil, safety: .never)
        }
    }
    public func restoreFromDeletedItems(messageID: String, destinationID: String = "inbox") async throws -> GraphMessage? {
        let trash = try await folder(.deleteditems)
        let current = try await message(id: messageID)
        guard current.parentFolderId == trash.id else { throw OutlookError.invalidArgument("Message is not in Deleted Items") }
        return try await mutate(messageID: messageID, mutation: .restore(to: destinationID))
    }
    public func createDraft(_ content: DraftContent, correlationID: String) async throws -> GraphMessage {
        try validateCorrelation(correlationID)
        guard case .object(var fields) = try Wire.json(content) else { throw OutlookError.invalidResponse("Draft encoding") }
        fields["internetMessageHeaders"] = .array([.object(["name": .string(Self.correlationHeader), "value": .string(correlationID)])])
        return try await post(GraphMessage.self, path: "me/messages", body: .object(fields))
    }
    public func updateDraft(id: String, content: DraftContent) async throws -> GraphMessage {
        let response = try await transport.request(transport.url("me/messages/\(GraphTransport.segment(id))"), method: "PATCH",
                                                  body: Wire.encoder().encode(content))
        return try Wire.decoder().decode(GraphMessage.self, from: response.data)
    }
    public enum ResponseKind: String, Sendable { case reply = "createReply", replyAll = "createReplyAll", forward = "createForward" }
    public func createResponseDraft(messageID: String, kind: ResponseKind, comment: String = "") async throws -> GraphMessage {
        // Graph headers are read-only on updates. Response drafts are reconciled using the persisted immutable draft ID.
        try await post(GraphMessage.self, path: "me/messages/\(GraphTransport.segment(messageID))/\(kind.rawValue)",
                       body: .object(["comment": .string(comment)]))
    }
    /// Low-level one-shot API. Prefer `send(operationID:ledger:)` for the durable operation queue.
    /// This call never retries POST, and any transport/5xx failure must be reconciled before another call.
    public func sendMail(_ content: DraftContent, correlationID: String) async throws {
        try validateCorrelation(correlationID)
        guard case .object(var fields) = try Wire.json(content) else { throw OutlookError.invalidResponse("Draft encoding") }
        fields["internetMessageHeaders"] = .array([.object(["name": .string(Self.correlationHeader), "value": .string(correlationID)])])
        do {
            _ = try await transport.request(transport.url("me/sendMail"), method: "POST", body: Wire.encoder().encode(
                JSONValue.object(["message": .object(fields), "saveToSentItems": .bool(true)])), safety: .never)
        } catch let error as GraphHTTPError where error.status < 500 && error.status != 408 { throw error }
        catch let error as OAuthError { throw error }
        catch { throw OutlookError.sendOutcomeUnknown }
    }
    public func send(operationID: String, ledger: any SendLedger) async throws -> SendOutcome {
        try await sendCoordinator.send(operationID: operationID, ledger: ledger, provider: self)
    }
    func validateCorrelation(_ id: String) throws {
        guard !id.isEmpty, id.utf8.count <= 128, id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }) else {
            throw OutlookError.invalidArgument("Correlation ID must be 1...128 alphanumeric, dash, dot or underscore characters")
        }
    }
}

struct MutationRequest: Sendable {
    let path: String
    let method: String
    let body: JSONValue?
    let safety: RetrySafety
}

public struct BulkAction: Sendable, Equatable {
    public let id: String
    public let messageID: String
    public let mutation: MessageMutation
    public init(id: String, messageID: String, mutation: MessageMutation) { self.id = id; self.messageID = messageID; self.mutation = mutation }
}
public struct BulkResult: Sendable, Equatable {
    public let id: String
    public let status: Int
    public let body: JSONValue?
    public let error: GraphHTTPError?
    public var succeeded: Bool { (200..<300).contains(status) }
}

/// A later chunk failed. Apply completedResults before reconciling the failed chunk; don't replay them.
public struct BulkExecutionError: Error, Sendable {
    public let completedResults: [BulkResult]
    public let indeterminateIDs: [String]
    public let unattemptedIDs: [String]
    public let underlyingError: any Error
}

extension GraphMailProvider {
    /// Graph allows at most 20 requests per batch. Returns each outcome; never replays a successful sibling.
    public func batch(_ actions: [BulkAction]) async throws -> [BulkResult] {
        guard Set(actions.map(\.id)).count == actions.count, actions.allSatisfy({ !$0.id.isEmpty }) else {
            throw OutlookError.invalidArgument("Batch action IDs must be nonempty and unique")
        }
        var results: [BulkResult] = []
        for start in stride(from: 0, to: actions.count, by: 20) {
            let chunk = Array(actions[start..<min(start + 20, actions.count)])
            var submitted = false
            do {
                try Task.checkCancellation()
                let requests: [JSONValue] = try chunk.map { action in
                    let request = try mutationRequest(messageID: action.messageID, mutation: action.mutation)
                    var fields: [String: JSONValue] = ["id": .string(action.id), "method": .string(request.method),
                        "url": .string("/" + request.path), "headers": .object(["Content-Type": .string("application/json"), "Prefer": .string("IdType=\"ImmutableId\"")])]
                    fields["body"] = request.body; return .object(fields)
                }
                submitted = true
                let reply = try await post(BatchReply.self, path: "$batch", body: .object(["requests": .array(requests)]))
                guard Set(reply.responses.map(\.id)).count == reply.responses.count,
                      Set(reply.responses.map(\.id)) == Set(chunk.map(\.id)) else { throw OutlookError.invalidResponse("Batch response IDs do not match request") }
                let byID = Dictionary(uniqueKeysWithValues: reply.responses.map { ($0.id, $0) })
                for action in chunk {
                    guard let item = byID[action.id] else { throw OutlookError.invalidResponse("Missing batch response") }
                    let headers = item.headers?.reduce(into: [String: String]()) { $0[$1.key.lowercased()] = $1.value }
                    let error = (200..<300).contains(item.status) ? nil : GraphHTTPError(status: item.status,
                        code: item.body?["error"]?["code"]?.string, message: item.body?["error"]?["message"]?.string,
                        requestID: headers?["request-id"], retryAfter: GraphRetryPolicy.retryAfter(headers?["retry-after"]))
                    results.append(.init(id: item.id, status: item.status, body: item.body, error: error))
                }
            } catch {
                throw BulkExecutionError(completedResults: results, indeterminateIDs: submitted ? chunk.map(\.id) : [],
                    unattemptedIDs: Array(actions.dropFirst(submitted ? start + chunk.count : start)).map(\.id), underlyingError: error)
            }
        }
        return results
    }
}
private struct BatchReply: Decodable {
    let responses: [Item]
    struct Item: Decodable { let id: String; let status: Int; let body: JSONValue?; let headers: [String: String]? }
}
