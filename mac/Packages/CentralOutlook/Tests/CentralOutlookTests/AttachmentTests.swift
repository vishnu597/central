import Foundation
import Testing
@testable import CentralOutlook

struct AttachmentTests {
    @Test func rawAttachmentDownloadStreamsToCallerPath() async throws {
        let h = try await Harness.make([.init("MIME content", headers: ["Content-Type": "message/rfc822"]) {
            #expect($0.url?.path == "/v1.0/me/messages/m/attachments/a/$value")
        }])
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try await h.provider.downloadAttachment(messageID: "m", attachmentID: "a", to: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == "MIME content")
        await h.done()
    }

    @Test func uploadSessionStreamsSequentialChunksWithoutBearer() async throws {
        let h = try await Harness.make([
            .init(##"{"uploadUrl":"https://outlook.office.com/upload?authtoken=secret","expirationDateTime":"2099-01-01T00:00:00Z","nextExpectedRanges":["0-"]}"##, status: 201) {
                #expect($0.url?.path.hasSuffix("/attachments/createUploadSession") == true)
                #expect(jsonBody($0)["AttachmentItem"]?["size"] == .number(3_500_000))
                #expect(jsonBody($0)["AttachmentItem"]?["contentId"] == .string("inline-image"))
            },
            .init(##"{"expirationDateTime":"2099-01-01T00:00:00Z","nextExpectedRanges":["3276800-"]}"##) {
                #expect($0.value(forHTTPHeaderField: "Authorization") == nil)
                #expect($0.value(forHTTPHeaderField: "Content-Range") == "bytes 0-3276799/3500000")
                #expect($0.value(forHTTPHeaderField: "Content-Length") == "3276800")
                #expect($0.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
            },
            .init(##"{"@odata.type":"#microsoft.graph.fileAttachment","id":"large"}"##, status: 201,
                  headers: ["Location": "https://outlook.office.com/attachment/large"]) {
                #expect($0.value(forHTTPHeaderField: "Authorization") == nil)
                #expect($0.value(forHTTPHeaderField: "Content-Range") == "bytes 3276800-3499999/3500000")
            }
        ])
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 7, count: 3_500_000).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        let session = try await h.provider.createUploadSession(draftID: "draft", name: "image", size: 3_500_000, contentID: "inline-image")
        let progress = Recorder<UploadProgress>()
        let receipt = try await h.provider.uploadFile(at: file, session: session) { await progress.add($0) }
        #expect(receipt.attachment?.id == "large")
        #expect(await progress.values.map(\.uploadedBytes) == [3_276_800, 3_500_000])
        #expect(await progress.values.last?.session.nextExpectedRanges == [])
        await h.done()
    }
    @Test func resumeQueriesServerOffsetAndHandlesExpiry() async throws {
        let h = try await Harness.make([
            .init(##"{"expirationDateTime":"2099-01-01T00:00:00Z","nextExpectedRanges":["3276800-"]}"##) { #expect($0.httpMethod == "GET"); #expect($0.value(forHTTPHeaderField: "Authorization") == nil) },
            .init("", status: 201) { #expect($0.value(forHTTPHeaderField: "Content-Range") == "bytes 3276800-3499999/3500000") },
            .init("", status: 204) { #expect($0.httpMethod == "DELETE"); #expect($0.value(forHTTPHeaderField: "Authorization") == nil) }
        ])
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 0, count: 3_500_000).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        let original = AttachmentUploadSession(uploadUrl: URL(string: "https://outlook.office.com/upload")!, expirationDateTime: .distantFuture)
        let updated = try await h.provider.uploadStatus(original)
        _ = try await h.provider.uploadFile(at: file, session: updated)
        try await h.provider.cancelUpload(original)
        let expired = AttachmentUploadSession(uploadUrl: original.uploadUrl, expirationDateTime: .distantPast)
        await #expect(throws: OutlookError.uploadExpired) { try await h.provider.uploadFile(at: file, session: expired) }
        await h.done()
    }
    @Test func smallFilesAndItemAttachmentsUseJSON() async throws {
        let h = try await Harness.make([
            .init(##"{"@odata.type":"#microsoft.graph.fileAttachment","id":"small"}"##, status: 201) {
                #expect(jsonBody($0)["contentBytes"] == .string("aGVsbG8="))
                #expect(jsonBody($0)["isInline"] == .bool(true))
            },
            .init(##"{"@odata.type":"#microsoft.graph.itemAttachment","id":"nested"}"##, status: 201) {
                #expect(jsonBody($0)["item"]?["subject"] == .string("Attached"))
            }, .init("", status: 204)
        ])
        _ = try await h.provider.addFileAttachment(draftID: "d", name: "f", data: Data("hello".utf8), contentID: "image")
        _ = try await h.provider.addItemAttachment(draftID: "d", name: "mail", item: .object(["@odata.type": .string("#microsoft.graph.message"), "subject": .string("Attached")]))
        try await h.provider.removeAttachment(draftID: "d", attachmentID: "small")
        await #expect(throws: OutlookError.self) { try await h.provider.addFileAttachment(draftID: "d", name: "too-big", data: Data(count: 3_000_000)) }
        await h.done()
    }
    @Test func uploadRejectsUnexpectedRangeWithoutStartingOver() async throws {
        let h = try await Harness.make([.init(##"{"expirationDateTime":"2099-01-01T00:00:00Z","nextExpectedRanges":["0-"]}"##)])
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(count: 3_500_000).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        await #expect(throws: OutlookError.self) {
            try await h.provider.uploadFile(at: file, session: .init(uploadUrl: URL(string: "https://outlook.office.com/upload")!, expirationDateTime: .distantFuture))
        }
        #expect(await h.scenario.requests.count == 1); await h.done()
    }
}
