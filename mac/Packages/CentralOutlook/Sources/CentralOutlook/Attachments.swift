import Foundation

public struct GraphAttachment: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let type: String?
    public let name: String?
    public let contentType: String?
    public let size: Int64?
    public let isInline: Bool?
    public let contentId: String?
    public let contentBytes: Data?
    public let item: JSONValue?
    public var kind: Kind {
        switch type?.lowercased() {
        case "#microsoft.graph.fileattachment", "microsoft.graph.fileattachment": .file
        case "#microsoft.graph.itemattachment", "microsoft.graph.itemattachment": .item
        default: .referenceOrUnknown
        }
    }
    public enum Kind: Sendable { case file, item, referenceOrUnknown }
    enum CodingKeys: String, CodingKey {
        case id, name, contentType, size, isInline, contentId, contentBytes, item
        case type = "@odata.type"
    }
    /// Resolve against sanitized HTML without fetching remote tracking resources. CID matching is case-sensitive.
    public static func inlineAttachment(forCID cid: String, in attachments: [GraphAttachment]) -> GraphAttachment? {
        let value = cid.hasPrefix("cid:") ? String(cid.dropFirst(4)) : cid
        let normalized = (value.removingPercentEncoding ?? value).trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        return attachments.first { $0.isInline == true && $0.contentId?.trimmingCharacters(in: CharacterSet(charactersIn: "<>")) == normalized }
    }
}

public struct AttachmentUploadSession: Codable, Sendable, Equatable {
    /// Preauthenticated credential URL. Persist securely, never log it or attach a bearer token.
    public let uploadUrl: URL
    public let expirationDateTime: Date
    public var nextExpectedRanges: [String]
    public init(uploadUrl: URL, expirationDateTime: Date, nextExpectedRanges: [String] = ["0-"]) {
        self.uploadUrl = uploadUrl; self.expirationDateTime = expirationDateTime; self.nextExpectedRanges = nextExpectedRanges
    }
}
public struct UploadProgress: Sendable, Equatable {
    public let uploadedBytes: Int64
    public let totalBytes: Int64
    public let session: AttachmentUploadSession
}
public struct UploadReceipt: Sendable, Equatable {
    public let attachment: GraphAttachment?
    public let location: String?
}

extension GraphMailProvider {
    public func attachments(messageID: String) async throws -> [GraphAttachment] {
        let path = "me/messages/\(GraphTransport.segment(messageID))/attachments"
        do {
            return try await attachmentPages(path: path, select: Self.attachmentSelect)
        } catch let error as GraphHTTPError where error.status == 400 {
            // `contentId` lives on fileAttachment, not the base attachment type, and Graph rejects
            // `$select` paths it can't resolve. Without `$select` the list still carries every
            // property (contentBytes included), so it's heavier but always accepted.
            return try await attachmentPages(path: path, select: nil)
        }
    }

    /// Base attachment fields plus the derived `contentId`, addressed by type cast so Graph can resolve it.
    static let attachmentSelect = "id,name,contentType,size,isInline,microsoft.graph.fileAttachment/contentId"

    private func attachmentPages(path: String, select: String?) async throws -> [GraphAttachment] {
        var result: [GraphAttachment] = []; var next: URL?; var seen = Set<URL>()
        repeat {
            let page = try await get(GraphPage<GraphAttachment>.self, path: path,
                query: select.map { [.init(name: "$select", value: $0)] } ?? [], continuation: next)
            result += page.value; next = page.nextLink
            if let next, !seen.insert(next).inserted { throw OutlookError.invalidResponse("Attachment paging loop") }
        } while next != nil
        return result
    }
    /// File attachment returns base64-decoded contentBytes; item attachment expands its structured item.
    public func attachment(messageID: String, attachmentID: String, expandItem: Bool = false) async throws -> GraphAttachment {
        try await get(GraphAttachment.self, path: attachmentPath(messageID, attachmentID),
                      query: expandItem ? [.init(name: "$expand", value: "microsoft.graph.itemAttachment/item")] : [])
    }
    /// Raw file bytes, or MIME for an attached Outlook item. Reference attachments don't support $value.
    public func downloadAttachment(messageID: String, attachmentID: String, to destination: URL) async throws {
        try await transport.download(transport.url(attachmentPath(messageID, attachmentID) + "/$value"), to: destination)
    }
    public func addFileAttachment(draftID: String, name: String, data: Data, contentType: String = "application/octet-stream",
                                  contentID: String? = nil) async throws -> GraphAttachment {
        guard data.count < Self.smallAttachmentLimit else { throw OutlookError.invalidArgument("Use an upload session for files of 3 MB or more") }
        var fields: [String: JSONValue] = ["@odata.type": .string("#microsoft.graph.fileAttachment"), "name": .string(name),
            "contentType": .string(contentType), "contentBytes": .string(data.base64EncodedString()), "isInline": .bool(contentID != nil)]
        fields["contentId"] = contentID.map(JSONValue.string)
        return try await post(GraphAttachment.self, path: "me/messages/\(GraphTransport.segment(draftID))/attachments", body: .object(fields))
    }
    /// Creates an attached Outlook message/event/contact from a caller-supplied typed JSON object.
    public func addItemAttachment(draftID: String, name: String, item: JSONValue) async throws -> GraphAttachment {
        guard case .object = item else { throw OutlookError.invalidArgument("An attached Outlook item must be a JSON object") }
        return try await post(GraphAttachment.self, path: "me/messages/\(GraphTransport.segment(draftID))/attachments", body: .object([
            "@odata.type": .string("#microsoft.graph.itemAttachment"), "name": .string(name), "item": item]))
    }
    public func removeAttachment(draftID: String, attachmentID: String) async throws {
        _ = try await transport.request(transport.url(attachmentPath(draftID, attachmentID)), method: "DELETE")
    }
    // Conservative decimal MB limits match the documented Graph boundary.
    public static let smallAttachmentLimit = 3_000_000
    public static let maximumAttachmentSize: Int64 = 150_000_000
    public func createUploadSession(draftID: String, name: String, size: Int64,
                                    contentType: String = "application/octet-stream", contentID: String? = nil) async throws -> AttachmentUploadSession {
        guard size >= Self.smallAttachmentLimit, size <= Self.maximumAttachmentSize else { throw OutlookError.invalidArgument("Upload size must be 3...150 MB") }
        var item: [String: JSONValue] = ["attachmentType": .string("file"), "name": .string(name), "size": .number(Double(size)),
            "contentType": .string(contentType), "isInline": .bool(contentID != nil)]
        item["contentId"] = contentID.map(JSONValue.string)
        return try await post(AttachmentUploadSession.self, path: "me/messages/\(GraphTransport.segment(draftID))/attachments/createUploadSession",
                              body: .object(["AttachmentItem": .object(item)]))
    }
    public func uploadStatus(_ session: AttachmentUploadSession) async throws -> AttachmentUploadSession {
        let response = try await transport.request(session.uploadUrl, authenticated: false)
        let status = try Wire.decoder().decode(UploadStatus.self, from: response.data)
        return .init(uploadUrl: session.uploadUrl, expirationDateTime: status.expirationDateTime, nextExpectedRanges: status.nextExpectedRanges)
    }
    public func cancelUpload(_ session: AttachmentUploadSession) async throws {
        _ = try await transport.request(session.uploadUrl, method: "DELETE", authenticated: false)
    }
    /// Sequential chunks below 4 MiB, aligned to 320 KiB. File reads stay off the main actor.
    /// Persist each session callback to support resume; query uploadStatus after an ambiguous chunk failure.
    public func uploadFile(at fileURL: URL, session initial: AttachmentUploadSession,
                           onProgress: @Sendable (UploadProgress) async throws -> Void = { _ in }) async throws -> UploadReceipt {
        let handle = try FileHandle(forReadingFrom: fileURL); defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard size >= Self.smallAttachmentLimit, size <= Self.maximumAttachmentSize else { throw OutlookError.invalidArgument("Upload size must be 3...150 MB") }
        var session = initial
        var offset = try uploadOffset(session.nextExpectedRanges, size: size)
        let chunkSize = 320 * 1024 * 10
        while offset < size {
            try Task.checkCancellation()
            guard session.expirationDateTime > .now else { throw OutlookError.uploadExpired }
            try handle.seek(toOffset: offset)
            let count = min(chunkSize, Int(size - offset))
            guard let data = try handle.read(upToCount: count), data.count == count else { throw OutlookError.invalidResponse("Attachment changed or truncated during upload") }
            let end = offset + UInt64(count)
            let response = try await transport.request(session.uploadUrl, method: "PUT", body: data,
                headers: ["Content-Type": "application/octet-stream", "Content-Length": String(count),
                          "Content-Range": "bytes \(offset)-\(end - 1)/\(size)"], authenticated: false)
            if response.status == 201 {
                guard end == size else { throw OutlookError.invalidResponse("Upload completed before all bytes were sent") }
                session.nextExpectedRanges = []
                try await onProgress(.init(uploadedBytes: Int64(size), totalBytes: Int64(size), session: session))
                return .init(attachment: try? Wire.decoder().decode(GraphAttachment.self, from: response.data), location: response.headers["location"])
            }
            let status = try Wire.decoder().decode(UploadStatus.self, from: response.data)
            session = .init(uploadUrl: session.uploadUrl, expirationDateTime: status.expirationDateTime, nextExpectedRanges: status.nextExpectedRanges)
            let next = try uploadOffset(session.nextExpectedRanges, size: size)
            guard next == end else { throw OutlookError.invalidResponse("Upload server reported a nonsequential range; query status before resuming") }
            offset = next
            try await onProgress(.init(uploadedBytes: Int64(offset), totalBytes: Int64(size), session: session))
        }
        throw OutlookError.invalidResponse("Upload session lacks final completion acknowledgement")
    }
    private func uploadOffset(_ ranges: [String], size: UInt64) throws -> UInt64 {
        guard ranges.count == 1, let range = ranges.first,
              let first = range.split(separator: "-", omittingEmptySubsequences: false).first,
              let offset = UInt64(first), offset < size else { throw OutlookError.invalidResponse("Invalid upload range") }
        return offset
    }
    private func attachmentPath(_ messageID: String, _ attachmentID: String) -> String {
        "me/messages/\(GraphTransport.segment(messageID))/attachments/\(GraphTransport.segment(attachmentID))"
    }
}
private struct UploadStatus: Decodable { let expirationDateTime: Date; let nextExpectedRanges: [String] }
