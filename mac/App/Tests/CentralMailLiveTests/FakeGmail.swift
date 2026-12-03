import CentralAuth
import Foundation

/// A small stateful Gmail REST server behind a URLProtocol (same approach as
/// CentralGmail's tests), so the real `GmailClient`/`GmailMailProvider` run unmodified.
final class FakeGmail: @unchecked Sendable {
    struct Message {
        var id: String
        var threadID: String
        var labels: Set<String>
        var from: String
        var to: String
        var subject: String
        var body: String
        var date: Date
    }

    let host = UUID().uuidString.lowercased() + ".test"
    var email: String { lock.withLock { address } }
    private var address: String
    private var sendAsEntries: [[String: Any]] = []
    private var sentRaw: [String] = []
    private var rejectsTokens = false
    private let lock = NSLock()
    private var messages: [String: Message] = [:]
    private var historyID = 100
    /// History ID at which each message was added (for `history.list` replay).
    private var addedAt: [String: Int] = [:]
    private var historyRequests = 0
    private var mutations: [(path: String, body: [String: Any])] = []
    /// draft id → (current message id, thread id, decoded raw MIME).
    private var drafts: [String: (messageID: String, threadID: String, raw: String)] = [:]
    private var draftCounter = 0
    private(set) var draftRequests: [String] = []

    init(email: String = "me@example.com") {
        self.address = email
        FakeGmailProtocol.register(self)
    }

    var session: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeGmailProtocol.self]
        return URLSession(configuration: config)
    }

    var baseURL: URL { URL(string: "https://\(host)/gmail/v1/users/me")! }

    /// The account signed in to this server (a reconnect as someone else changes it).
    func setEmail(_ email: String) { lock.withLock { address = email } }
    func setSendAs(_ entries: [[String: Any]]) { lock.withLock { sendAsEntries = entries } }
    /// Every request answers 401, as after the user revokes Central's access.
    func setRejectsTokens(_ value: Bool) { lock.withLock { rejectsTokens = value } }
    /// Raw RFC 5322 messages received by `messages/send`, decoded.
    var sent: [String] { lock.withLock { sentRaw } }

    func add(_ message: Message) {
        lock.withLock { historyID += 1; messages[message.id] = message; addedAt[message.id] = historyID }
    }

    /// `users.history.list` calls so far (one per incremental sync pass).
    var historyCalls: Int { lock.withLock { historyRequests } }

    /// A draft made on another device: a DRAFT-labelled message plus its `users.drafts` entry.
    func addDraft(id: String, message: Message) {
        lock.withLock {
            messages[message.id] = message
            drafts[id] = (message.id, message.threadID, "Subject: \(message.subject)\r\n\r\n\(message.body)")
            historyID += 1
        }
    }

    var draftIDs: [String] { lock.withLock { drafts.keys.sorted() } }
    func draftRaw(_ id: String) -> String? { lock.withLock { drafts[id]?.raw } }
    /// Decoded raw MIME of every `messages.send`.
    var sentMessages: [String] { lock.withLock { sentRaw } }

    func labels(ofThread thread: String) -> Set<String> {
        lock.withLock { messages.values.filter { $0.threadID == thread }.reduce(into: Set()) { $0.formUnion($1.labels) } }
    }

    /// Thread mutation requests seen so far (`modify`/`trash` paths).
    var mutationPaths: [String] { lock.withLock { mutations.map(\.path) } }

    // MARK: Routing

    func respond(to request: URLRequest, body: Data) -> (Int, Data) {
        let path = request.url!.path.replacingOccurrences(of: "/gmail/v1/users/me", with: "")
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let parts = path.split(separator: "/").map(String.init)
        return lock.withLock { () -> (Int, Data) in
            if rejectsTokens { return (401, Data(#"{"error":{"code":401,"message":"Invalid Credentials"}}"#.utf8)) }
            switch (request.httpMethod ?? "GET", parts.first, parts.count) {
            case ("GET", "settings", 2) where parts[1] == "sendAs":
                let primary: [String: Any] = ["sendAsEmail": address, "displayName": "Me", "isPrimary": true, "isDefault": sendAsEntries.isEmpty]
                return json(["sendAs": [primary] + sendAsEntries])
            case ("POST", "messages", 2) where parts[1] == "send":
                let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                var raw = (object["raw"] as? String ?? "").replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                raw += String(repeating: "=", count: (4 - raw.count % 4) % 4)
                sentRaw.append(Data(base64Encoded: raw).map { String(decoding: $0, as: UTF8.self) } ?? "")
                historyID += 1
                return json(["id": "sent-\(sentRaw.count)", "threadId": object["threadId"] as? String ?? "sent-\(sentRaw.count)", "labelIds": ["SENT"]])
            case ("GET", "profile", 1):
                return json(["emailAddress": address, "messagesTotal": messages.count, "threadsTotal": messages.count,
                             "historyId": String(historyID)])
            case ("GET", "labels", 1):
                return json(["labels": ["INBOX", "SENT", "DRAFT", "TRASH", "SPAM", "STARRED", "UNREAD", "IMPORTANT"]
                    .map { ["id": $0, "name": $0, "type": "system"] } + [["id": "Label_1", "name": "Receipts", "type": "user"]]])
            case ("GET", "messages", 1):
                let label = query.first { $0.name == "labelIds" }?.value
                let ids = messages.values.filter { label == nil || $0.labels.contains(label!) }
                    .sorted { $0.date > $1.date }.map { ["id": $0.id, "threadId": $0.threadID] }
                return json(["messages": ids, "resultSizeEstimate": ids.count])
            case ("GET", "messages", 2):
                guard let message = messages[parts[1]] else { return (404, Data("{}".utf8)) }
                return json(full(message))
            case ("POST", "drafts", 1), ("PUT", "drafts", 2):
                let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                let message = object["message"] as? [String: Any] ?? [:]
                let raw = Self.decode(message["raw"] as? String ?? "")
                if parts.count == 2, drafts[parts[1]] == nil { return (404, Data("{}".utf8)) }
                draftCounter += 1
                let id = parts.count == 2 ? parts[1] : "r-\(draftCounter)"
                let messageID = "dm-\(draftCounter)"
                let thread = message["threadId"] as? String ?? "dt-\(draftCounter)"
                drafts[id] = (messageID, thread, raw)
                draftRequests.append("\(request.httpMethod ?? "") \(id)")
                return json(["id": id, "message": ["id": messageID, "threadId": thread, "labelIds": ["DRAFT"]]])
            case ("GET", "drafts", 1):
                let list = drafts.sorted { $0.key < $1.key }.map { ["id": $0.key, "message": ["id": $0.value.messageID, "threadId": $0.value.threadID]] }
                return json(["drafts": list, "resultSizeEstimate": list.count])
            case ("GET", "drafts", 2):
                guard let draft = drafts[parts[1]] else { return (404, Data("{}".utf8)) }
                if let message = messages[draft.messageID] { return json(["id": parts[1], "message": full(message)]) }
                return json(["id": parts[1], "message": ["id": draft.messageID, "threadId": draft.threadID, "labelIds": ["DRAFT"]]])
            case ("DELETE", "drafts", 2):
                draftRequests.append("DELETE \(parts[1])")
                guard let draft = drafts.removeValue(forKey: parts[1]) else { return (404, Data("{}".utf8)) }
                messages[draft.messageID] = nil
                return (204, Data())
            case ("GET", "history", 1):
                historyRequests += 1
                let start = Int(query.first { $0.name == "startHistoryId" }?.value ?? "") ?? historyID
                let added = addedAt.filter { $0.value > start }.sorted { $0.value < $1.value }
                let records: [[String: Any]] = added.compactMap { id, at in
                    guard let message = messages[id] else { return nil }
                    return ["id": String(at), "messagesAdded": [["message": ["id": id, "threadId": message.threadID]]]]
                }
                return json(["history": records, "historyId": String(historyID)])
            case ("POST", "threads", 3) where parts[2] == "modify":
                let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                let add = object["addLabelIds"] as? [String] ?? [], remove = object["removeLabelIds"] as? [String] ?? []
                mutations.append((path, object))
                for (id, var message) in messages where message.threadID == parts[1] {
                    message.labels.formUnion(add)
                    message.labels.subtract(remove)
                    messages[id] = message
                }
                historyID += 1
                return json(["id": parts[1]])
            case ("POST", "threads", 3) where parts[2] == "trash" || parts[2] == "untrash":
                mutations.append((path, [:]))
                for (id, var message) in messages where message.threadID == parts[1] {
                    if parts[2] == "trash" { message.labels.insert("TRASH"); message.labels.remove("INBOX") }
                    else { message.labels.remove("TRASH") }
                    messages[id] = message
                }
                historyID += 1
                return json(["id": parts[1]])
            default:
                return (404, Data(#"{"error":{"code":404,"message":"not found"}}"#.utf8))
            }
        }
    }

    private func full(_ m: Message) -> [String: Any] {
        let date = DateFormatter.rfc2822.string(from: m.date)
        let encoded = Data(m.body.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return [
            "id": m.id, "threadId": m.threadID, "labelIds": Array(m.labels).sorted(), "snippet": String(m.body.prefix(80)),
            "historyId": String(historyID), "internalDate": String(Int64(m.date.timeIntervalSince1970 * 1000)), "sizeEstimate": 500,
            "payload": [
                "partId": "", "mimeType": "text/plain",
                "headers": [
                    ["name": "From", "value": m.from], ["name": "To", "value": m.to], ["name": "Subject", "value": m.subject],
                    ["name": "Date", "value": date], ["name": "Message-ID", "value": "<\(m.id)@example.com>"],
                    ["name": "Content-Type", "value": "text/plain; charset=UTF-8"],
                ],
                "body": ["size": m.body.utf8.count, "data": encoded],
            ] as [String: Any],
        ]
    }

    private static func decode(_ base64URL: String) -> String {
        var value = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        value += String(repeating: "=", count: (4 - value.count % 4) % 4)
        return Data(base64Encoded: value).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    private func json(_ object: Any) -> (Int, Data) {
        (200, (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }
}

private extension DateFormatter {
    static let rfc2822: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return f
    }()
}

final class FakeGmailProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: FakeGmail] = [:]
    static func register(_ server: FakeGmail) { lock.withLock { servers[server.host] = server } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let host = request.url?.host, let server = Self.lock.withLock({ Self.servers[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        let (status, data) = server.respond(to: request, body: body)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

actor StaticTokens: AccessTokenProvider {
    func accessToken(for accountID: AccountID) -> String { "test-token" }
    func refreshAccessToken(for accountID: AccountID, rejectedToken: String) -> String { "test-token-2" }
}

actor MemoryCredentials: CredentialStore {
    private var values: [String: OAuthCredential] = [:]
    func load(accountID: String) -> OAuthCredential? { values[accountID] }
    func save(_ credential: OAuthCredential, accountID: String) { values[accountID] = credential }
    func delete(accountID: String) { values[accountID] = nil }
}
