import Foundation

public struct GmailAddress: Sendable, Codable, Equatable {
    public let address: String
    public let displayName: String?
    public init(_ address: String, displayName: String? = nil) throws {
        guard address.utf8.allSatisfy({ $0 > 32 && $0 < 127 && ![34, 40, 41, 44, 58, 59, 60, 62, 91, 92, 93].contains($0) }),
              address.split(separator: "@", omittingEmptySubsequences: false).count == 2,
              !address.hasPrefix("@"), !address.hasSuffix("@"), address.utf8.count <= 254 else {
            throw GmailError.invalidArgument("Expected a single ASCII mailbox address (use an IDNA domain)")
        }
        try MessageBuilder.validateHeader(displayName ?? "")
        self.address = address; self.displayName = displayName
    }
}

public struct GmailOutgoingAttachment: Sendable, Codable, Equatable {
    public var filename: String
    public var mimeType: String
    public var data: Data
    /// Set to the cid: identifier referenced by the HTML, without angle brackets.
    public var contentID: String?
    public init(filename: String, mimeType: String, data: Data, contentID: String? = nil) {
        self.filename = filename; self.mimeType = mimeType; self.data = data; self.contentID = contentID
    }
}

/// Persist this (especially messageID), or the resulting wire data, before enqueuing a send.
public struct OutgoingMail: Sendable, Codable {
    public var from: GmailAddress
    public var to: [GmailAddress]
    public var cc: [GmailAddress]
    public var bcc: [GmailAddress]
    public var subject: String
    public var plainText: String?
    public var html: String?
    public var attachments: [GmailOutgoingAttachment]
    public var messageID: String
    public var date: Date
    public var inReplyTo: String?
    public var references: [String]

    public init(from: GmailAddress, to: [GmailAddress], cc: [GmailAddress] = [], bcc: [GmailAddress] = [],
                subject: String, plainText: String? = nil, html: String? = nil, attachments: [GmailOutgoingAttachment] = [],
                messageID: String = "<\(UUID().uuidString.lowercased())@central.local>", date: Date = Date(),
                inReplyTo: String? = nil, references: [String] = []) {
        self.from = from; self.to = to; self.cc = cc; self.bcc = bcc
        self.subject = subject; self.plainText = plainText; self.html = html; self.attachments = attachments
        self.messageID = messageID; self.date = date; self.inReplyTo = inReplyTo; self.references = references
    }
}

public struct RFC5322Message: Sendable {
    public let data: Data
    public let messageID: String
    public var base64URL: String { Base64URL.encode(data) }
}

public enum MessageBuilder {
    public static func build(_ mail: OutgoingMail) throws -> RFC5322Message {
        guard !mail.to.isEmpty || !mail.cc.isEmpty || !mail.bcc.isEmpty else { throw GmailError.invalidArgument("A recipient is required") }
        try validateHeader(mail.subject)
        try validateID(mail.messageID)
        if let reply = mail.inReplyTo { try validateID(reply) }
        for reference in mail.references { try validateID(reference) }
        // Revalidate decoded Codable values as well as those created by GmailAddress.init.
        for address in [mail.from] + mail.to + mail.cc + mail.bcc { _ = try GmailAddress(address.address, displayName: address.displayName) }
        for attachment in mail.attachments {
            try validateHeader(attachment.filename)
            guard attachment.mimeType.range(of: #"^[A-Za-z0-9!#$&^_.+-]+/[A-Za-z0-9!#$&^_.+-]+$"#, options: .regularExpression) != nil else {
                throw GmailError.invalidArgument("Invalid attachment media type")
            }
            if let id = attachment.contentID {
                guard !id.isEmpty, id.utf8.allSatisfy({ $0 > 32 && $0 < 127 && $0 != 60 && $0 != 62 }) else { throw GmailError.invalidArgument("Invalid Content-ID") }
            }
        }
        var headers = [fold("From", address(mail.from))]
        if !mail.to.isEmpty { headers.append(fold("To", mail.to.map(address).joined(separator: ", "))) }
        if !mail.cc.isEmpty { headers.append(fold("Cc", mail.cc.map(address).joined(separator: ", "))) }
        if !mail.bcc.isEmpty { headers.append(fold("Bcc", mail.bcc.map(address).joined(separator: ", "))) }
        headers.append(fold("Subject", encodedWords(mail.subject)))
        headers.append("Message-ID: \(mail.messageID)")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        headers.append("Date: \(formatter.string(from: mail.date))")
        if let reply = mail.inReplyTo { headers.append("In-Reply-To: \(reply)") }
        if !mail.references.isEmpty { headers.append(fold("References", mail.references.joined(separator: " "))) }
        headers.append("MIME-Version: 1.0")

        let inline = mail.attachments.filter { $0.contentID != nil && mail.html != nil }
        let files = mail.attachments.filter { $0.contentID == nil || mail.html == nil }
        var htmlPart = mail.html.map { textPart($0, type: "text/html") }
        if let html = htmlPart, !inline.isEmpty { htmlPart = multipart("related", [html] + inline.map(attachmentPart)) }
        var body: String
        if let plain = mail.plainText, let html = htmlPart { body = multipart("alternative", [textPart(plain, type: "text/plain"), html]) }
        else { body = htmlPart ?? textPart(mail.plainText ?? "", type: "text/plain") }
        if !files.isEmpty { body = multipart("mixed", [body] + files.map(attachmentPart)) }
        let wire = headers.joined(separator: "\r\n") + "\r\n" + body
        guard wire.components(separatedBy: "\r\n").allSatisfy({ $0.utf8.count <= 998 }) else { throw GmailError.invalidArgument("A header exceeds the RFC 5322 line limit") }
        return RFC5322Message(data: Data(wire.utf8), messageID: mail.messageID)
    }

    static func validateHeader(_ value: String) throws {
        guard !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { throw GmailError.invalidArgument("Header contains a control character") }
    }
    private static func validateID(_ value: String) throws {
        guard value.hasPrefix("<"), value.hasSuffix(">"), value.utf8.count < 900 else { throw GmailError.invalidArgument("Message-ID must be enclosed in angle brackets") }
        let inner = value.dropFirst().dropLast()
        guard inner.contains("@"), inner.utf8.allSatisfy({ $0 > 32 && $0 < 127 && $0 != 60 && $0 != 62 && $0 != 34 }) else {
            throw GmailError.invalidArgument("Invalid Message-ID")
        }
    }
    private static func address(_ mailbox: GmailAddress) -> String {
        guard let name = mailbox.displayName, !name.isEmpty else { return mailbox.address }
        return encodedWords(name) + " <\(mailbox.address)>"
    }
    private static func encodedWords(_ value: String) -> String {
        guard !value.isEmpty else { return "" }
        var chunks: [Data] = [], current = Data()
        for scalar in value.unicodeScalars {
            let bytes = Data(String(scalar).utf8)
            if current.count + bytes.count > 39 { chunks.append(current); current = Data() }
            current.append(bytes)
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks.map { "=?UTF-8?B?\($0.base64EncodedString())?=" }.joined(separator: " ")
    }
    private static func fold(_ name: String, _ value: String) -> String {
        var result = name + ":", length = name.utf8.count + 1
        for word in value.split(separator: " ", omittingEmptySubsequences: true) {
            if length + word.utf8.count + 1 > 78 { result += "\r\n " + word; length = 1 + word.utf8.count }
            else { result += " " + word; length += 1 + word.utf8.count }
        }
        return result
    }
    private static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
    }
    private static func textPart(_ text: String, type: String) -> String {
        "Content-Type: \(type); charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n" + base64Lines(Data(normalized(text).utf8)) + "\r\n"
    }
    private static func attachmentPart(_ attachment: GmailOutgoingAttachment) -> String {
        // RFC 2231 continuation segments keep long Unicode filenames inside the line limit.
        let encoded = attachment.filename.utf8.map { String(format: "%%%02X", $0) }
        var segments: [String] = []
        for start in stride(from: 0, to: encoded.count, by: 15) { segments.append(encoded[start..<min(start + 15, encoded.count)].joined()) }
        if segments.isEmpty { segments = [""] }
        let params = segments.enumerated().map { index, segment in " filename*\(index)*=\(index == 0 ? "utf-8''" : "")\(segment)" }.joined(separator: ";\r\n")
        var headers = "Content-Type: \(attachment.mimeType)\r\nContent-Disposition: \(attachment.contentID == nil ? "attachment" : "inline");\r\n\(params)\r\nContent-Transfer-Encoding: base64\r\n"
        if let id = attachment.contentID { headers += "Content-ID: <\(id)>\r\n" }
        return headers + "\r\n" + base64Lines(attachment.data) + "\r\n"
    }
    private static func multipart(_ subtype: String, _ parts: [String]) -> String {
        let boundary = "central-" + UUID().uuidString.lowercased()
        return "Content-Type: multipart/\(subtype); boundary=\"\(boundary)\"\r\n\r\n" + parts.map { "--\(boundary)\r\n" + $0 }.joined() + "--\(boundary)--\r\n"
    }
    private static func base64Lines(_ data: Data) -> String {
        data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
    }
}
