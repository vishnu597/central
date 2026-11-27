import Foundation
import Testing
@testable import CentralGmail

@Test func rawMultipartDecodesCharsetsAttachmentsAndEncodedWords() throws {
    let parsed = try MIMEParser.parse(raw: loadFixture("raw-multipart", extension: "eml"))
    #expect(parsed.header("From") == "José <jose@example.com>")
    #expect(parsed.header("Subject") == "Hello ✓ é")
    #expect(parsed.plainText == "café softbreak=yes")
    #expect(parsed.html == "<p>café</p>")
    #expect(parsed.attachments.count == 2)
    #expect(parsed.attachments[0].isInline)
    #expect(parsed.attachments[0].contentID == "logo")
    #expect(parsed.attachments[0].data == Data([0, 1, 2, 3]))
    #expect(parsed.attachments[1].filename == "résumé;2026.pdf")
    #expect(parsed.attachments[1].data == Data([255, 0, 1]))
    #expect(!parsed.attachments[1].isInline)
}

@Test func gmailPayloadIsDecodedOnceAndRemoteAttachmentsRemainLazy() throws {
    let message = try JSONDecoder().decode(GmailMessage.self, from: loadFixture("message-full"))
    let parsed = try MIMEParser.parse(payload: #require(message.payload))
    #expect(parsed.header("subject") == "Hello ✓")
    #expect(parsed.plainText == "Price = 3D")
    #expect(parsed.html == "<p>Hello</p>")
    #expect(parsed.attachments.map(\.remoteAttachmentID) == ["remote-inline", "remote-pdf"])
    #expect(parsed.attachments.allSatisfy { $0.data == nil })
    #expect(message.receivedAt == Date(timeIntervalSince1970: 1_700_000_000))
}

@Test func quotedPrintableBase64URLAndWindowsCharsetEdges() throws {
    #expect(String(decoding: MIMEParser.quotedPrintable(Data("a=3Db=\r\nc=\nd=ZZ=".utf8)), as: UTF8.self) == "a=bcd=ZZ=")
    #expect(MIMEParser.decodeHeader("=?windows-1252?Q?=80_rates?=") == "€ rates")
    #expect(MIMEParser.decodeHeader("=?UTF-8?B?%%%?=") == "=?UTF-8?B?%%%?=")
    #expect(MIMEParser.decodeHeader("literal =?UTF-8?Q?one?=   =?UTF-8?Q?two?= suffix") == "literal onetwo suffix")
    for data in [Data(), Data([255]), Data([251, 255]), Data([1, 2, 3])] {
        #expect(try Base64URL.decode(Base64URL.encode(data)) == data)
    }
    #expect(throws: GmailError.self) { try Base64URL.decode("!") }
}

@Test func boundariesMustBeWholeLines() throws {
    let raw = "Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Type: text/plain\r\n\r\nkeep --b in body\r\n--b-not-a-boundary\r\n--b--\r\n"
    let parsed = try MIMEParser.parse(raw: Data(raw.utf8))
    #expect(parsed.plainText == "keep --b in body\r\n--b-not-a-boundary")
}

@Test func largeRemoteTextBodyIsNotAnAttachment() throws {
    let json = #"{"mimeType":"text/plain","headers":[{"name":"Content-Type","value":"text/plain; charset=ISO-8859-1"}],"body":{"attachmentId":"large-text","size":1000000}}"#
    let payload = try JSONDecoder().decode(MIMEPart.self, from: Data(json.utf8))
    let parsed = try MIMEParser.parse(payload: payload)
    #expect(parsed.plainText == nil)
    #expect(parsed.attachments.isEmpty)
    let remote = try #require(parsed.remoteBodyParts.first)
    #expect(remote.attachmentID == "large-text")
    #expect(remote.decode(Data([99, 97, 102, 233])) == "café")
}

@Test func deeplyNestedMIMEIsRejected() throws {
    var raw = "Content-Type: text/plain\r\n\r\nbody"
    for index in 0..<42 {
        raw = "Content-Type: multipart/mixed; boundary=b\(index)\r\n\r\n--b\(index)\r\n" + raw + "\r\n--b\(index)--\r\n"
    }
    #expect(throws: GmailError.self) { try MIMEParser.parse(raw: Data(raw.utf8)) }
}

@Test func builderRoundTripsUnicodeRepliesInlineImagesAndFiles() throws {
    let filename = String(repeating: "résumé", count: 30) + ".pdf"
    let mail = OutgoingMail(from: try GmailAddress("sender@example.com", displayName: "José Sender"),
                            to: [try GmailAddress("recipient@example.com")], bcc: [try GmailAddress("hidden@example.com")],
                            subject: String(repeating: "Hello ✓ ", count: 20), plainText: "Hello\nworld", html: "<p>Hello<img src=\"cid:logo\"></p>",
                            attachments: [.init(filename: "logo.png", mimeType: "image/png", data: Data([0, 1, 255]), contentID: "logo"),
                                          .init(filename: filename, mimeType: "application/pdf", data: Data([9, 8, 7]))],
                            messageID: "<stable@example.com>", date: Date(timeIntervalSince1970: 0),
                            inReplyTo: "<parent@example.com>", references: ["<root@example.com>", "<parent@example.com>"])
    let built = try MessageBuilder.build(mail)
    let parsed = try MIMEParser.parse(raw: built.data)
    #expect(parsed.header("Subject") == mail.subject)
    #expect(parsed.header("Message-ID") == mail.messageID)
    #expect(parsed.header("In-Reply-To") == "<parent@example.com>")
    #expect(parsed.header("References") == "<root@example.com> <parent@example.com>")
    #expect(parsed.header("Bcc") == "hidden@example.com")
    #expect(parsed.plainText == "Hello\r\nworld")
    #expect(parsed.attachments.count == 2)
    #expect(parsed.attachments[0].isInline)
    #expect(parsed.attachments[1].filename == filename)
    #expect(parsed.attachments[1].data == Data([9, 8, 7]))
    #expect(try Base64URL.decode(built.base64URL) == built.data)
    let wire = String(decoding: built.data, as: UTF8.self)
    #expect(wire.contains("multipart/alternative"))
    #expect(wire.contains("multipart/related"))
    #expect(wire.components(separatedBy: "\r\n").allSatisfy { $0.utf8.count <= 998 })
    #expect(!wire.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
}

@Test func builderRejectsHeaderInjectionAndInvalidRecipients() throws {
    #expect(throws: GmailError.self) { try GmailAddress("victim@example.com\r\nBcc: bad@example.com") }
    var mail = OutgoingMail(from: try GmailAddress("s@example.com"), to: [try GmailAddress("r@example.com")], subject: "hello\r\nBcc: bad@example.com")
    #expect(throws: GmailError.self) { try MessageBuilder.build(mail) }
    mail.subject = "safe"
    mail.messageID = "<bad@example.com>\r\nX: evil"
    #expect(throws: GmailError.self) { try MessageBuilder.build(mail) }
    mail.messageID = "<safe@example.com>"
    mail.attachments = [.init(filename: "file", mimeType: "text/plain\r\nX: evil", data: Data())]
    #expect(throws: GmailError.self) { try MessageBuilder.build(mail) }
}
