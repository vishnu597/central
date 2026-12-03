import CentralCore
import Foundation

extension GraphMailProvider {
    /// `GET /me/mailFolders/drafts/messages` — ids, versions and correlation headers only.
    public func draftMessages(pageSize: Int = 100, continuation: URL? = nil) async throws -> GraphPage<GraphMessage> {
        guard (1...1000).contains(pageSize) else { throw OutlookError.invalidArgument("pageSize must be 1...1000") }
        return try await get(GraphPage<GraphMessage>.self, path: "me/mailFolders/drafts/messages", query: [
            .init(name: "$select", value: "id,conversationId,changeKey,lastModifiedDateTime,isDraft,internetMessageHeaders"),
            .init(name: "$top", value: String(pageSize)),
        ], continuation: continuation)
    }

    /// `DELETE /me/messages/{id}`. Graph moves the item to Deleted Items.
    public func deleteMessage(id: String) async throws {
        _ = try await transport.request(transport.url("me/messages/\(GraphTransport.segment(id))"), method: "DELETE")
    }

    /// The message's current `changeKey` (the draft version after attachment changes).
    func changeKey(messageID: String) async throws -> GraphMessage {
        try await get(GraphMessage.self, path: "me/messages/\(GraphTransport.segment(messageID))",
                      query: [.init(name: "$select", value: "id,conversationId,changeKey,lastModifiedDateTime")])
    }
}

extension OutlookMailProvider {
    /// Creates a draft in Drafts (`POST /me/messages`, carrying the draft header as the
    /// correlation header so `findDraft` can recover a lost create) or `PATCH`es it, then
    /// brings its file attachments in line with the request (adds missing ones, removes ones
    /// no longer in the draft; matched by file name). Returns the final `changeKey` as version.
    public func saveDraft(_ request: SendRequest, replacing existing: RemoteDraftRef?) async throws -> RemoteDraftRef {
        try await draftMapped {
            let correlation = Self.correlationID(for: request.messageIDHeader)
            let content = Self.draftContent(request)
            var message = if let existing { try await graph.updateDraft(id: existing.draftID, content: content) }
                          else { try await graph.createDraft(content, correlationID: correlation) }
            if try await syncAttachments(request.attachments, draftID: message.id, serverMayHaveSome: existing != nil && message.hasAttachments != false) {
                let latest = try await graph.changeKey(messageID: message.id)
                message.changeKey = latest.changeKey
                message.lastModifiedDateTime = latest.lastModifiedDateTime ?? message.lastModifiedDateTime
            }
            return Self.draftRef(message, header: request.messageIDHeader)
        }
    }

    static func draftContent(_ request: SendRequest) -> DraftContent {
        DraftContent(
            subject: request.subject,
            body: request.body.html.map { GraphBody($0, format: .html) } ?? GraphBody(request.body.plainText, format: .text),
            to: request.to.map { GraphRecipient($0.address, name: $0.name) },
            cc: request.cc.map { GraphRecipient($0.address, name: $0.name) },
            bcc: request.bcc.map { GraphRecipient($0.address, name: $0.name) })
    }

    /// Returns whether anything changed.
    private func syncAttachments(_ wanted: [OutgoingAttachment], draftID: String, serverMayHaveSome: Bool) async throws -> Bool {
        var present = serverMayHaveSome ? try await graph.attachments(messageID: draftID).filter { $0.kind == .file && $0.isInline != true } : []
        var changed = false
        var missing: [OutgoingAttachment] = []
        for attachment in wanted {
            if let index = present.firstIndex(where: { $0.name == attachment.filename }) { present.remove(at: index) }
            else { missing.append(attachment) }
        }
        for stale in present {
            try await graph.removeAttachment(draftID: draftID, attachmentID: stale.id)
            changed = true
        }
        for attachment in missing {
            if attachment.byteCount < Int64(GraphMailProvider.smallAttachmentLimit) {
                _ = try await graph.addFileAttachment(draftID: draftID, name: attachment.filename,
                                                      data: try Data(contentsOf: attachment.fileURL), contentType: attachment.mimeType)
            } else {
                let session = try await graph.createUploadSession(draftID: draftID, name: attachment.filename,
                                                                  size: attachment.byteCount, contentType: attachment.mimeType)
                _ = try await graph.uploadFile(at: attachment.fileURL, session: session)
            }
            changed = true
        }
        return changed
    }

    public func deleteDraft(_ draftID: String) async throws {
        try await draftMapped { try await graph.deleteMessage(id: draftID) }
    }

    public func drafts() async throws -> [RemoteDraftRef] {
        try await draftMapped {
            var refs: [RemoteDraftRef] = [], next: URL?, seen = Set<URL>()
            repeat {
                let page = try await graph.draftMessages(continuation: next)
                refs += page.value.filter { $0.isDraft != false }.map { Self.draftRef($0, header: nil) }
                next = page.nextLink
                if let next, !seen.insert(next).inserted { throw OutlookError.invalidResponse("Drafts paging loop") }
            } while next != nil && refs.count < 10_000
            return refs
        }
    }

    public func draft(id: String) async throws -> RemoteDraft {
        try await draftMapped {
            async let detail = graph.message(id: id, format: .html)
            async let attachments = graph.attachments(messageID: id)
            let graphMessage = try await detail
            var message = Self.remoteMessage(graphMessage, folderID: nil)
            message.attachments = try await attachments.compactMap(Self.remoteAttachment)
            return RemoteDraft(ref: Self.draftRef(graphMessage, header: nil), message: message)
        }
    }

    /// Scans Drafts for the correlation header (Graph can't filter on headers). Bounded; `nil` isn't proof.
    public func findDraft(messageIDHeader: String) async throws -> RemoteDraftRef? {
        let correlation = Self.correlationID(for: messageIDHeader)
        return try await draftMapped {
            var next: URL?
            for _ in 0..<10 {
                let page = try await graph.draftMessages(continuation: next)
                if let match = page.value.first(where: { message in
                    message.internetMessageHeaders?.contains {
                        $0.name.lowercased() == GraphMailProvider.correlationHeader && $0.value == correlation
                    } == true
                }) { return Self.draftRef(match, header: messageIDHeader) }
                guard let link = page.nextLink else { return nil }
                next = link
            }
            return nil
        }
    }

    static func draftRef(_ message: GraphMessage, header: String?) -> RemoteDraftRef {
        RemoteDraftRef(draftID: message.id, messageID: message.id, conversationID: message.conversationId.map(ConversationID.init),
                       version: message.changeKey ?? message.lastModifiedDateTime.map { "\($0.timeIntervalSince1970)" } ?? message.id,
                       messageIDHeader: header, updatedAt: message.lastModifiedDateTime)
    }

    private func draftMapped<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch { throw Self.providerError(error) }
    }
}
