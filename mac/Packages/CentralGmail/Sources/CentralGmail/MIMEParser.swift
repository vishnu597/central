import Foundation
import CoreFoundation

public struct ParsedAttachment: Sendable, Equatable {
    public let filename: String?
    public let mimeType: String
    public let contentID: String?
    public let isInline: Bool
    public let data: Data?
    public let remoteAttachmentID: String?
    public let partID: String?
    public let size: Int?
}

public struct ParsedMail: Sendable, Equatable {
    public var headers: [MessageHeader] = []
    public var plainText: String?
    public var html: String?
    public var attachments: [ParsedAttachment] = []
    public var remoteBodyParts: [RemoteBodyPart] = []
    public func header(_ name: String) -> String? { headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value }
}

/// Gmail can move a large text body to the attachments endpoint without making it an attachment.
public struct RemoteBodyPart: Sendable, Equatable {
    public let attachmentID: String
    public let mimeType: String
    public let charset: String?
    public let partID: String?
    public func decode(_ data: Data) -> String { MIMEParser.decodeText(data, charset: charset) }
}

/// Parses content only. HTML must be sanitized and remote resources blocked by the reader.
public enum MIMEParser {
    public static func parse(raw: Data) throws -> ParsedMail {
        var result = ParsedMail()
        var count = 0
        try parseRawPart(raw, depth: 0, count: &count, root: true, into: &result)
        return result
    }

    public static func parse(payload: MIMEPart) throws -> ParsedMail {
        var result = ParsedMail()
        result.headers = (payload.headers ?? []).map { MessageHeader(name: $0.name, value: decodeHeader($0.value)) }
        var count = 0
        try parseAPIPart(payload, depth: 0, count: &count, into: &result)
        return result
    }

    public static func decodeHeader(_ value: String) -> String {
        let pattern = #"=\?([^?\s]+)\?([bBqQ])\?([^?]*)\?="#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return value }
        let source = value as NSString
        let matches = regex.matches(in: value, range: NSRange(location: 0, length: source.length))
        var output = "", previousEnd = 0
        var previousWasEncoded = false
        for match in matches {
            let gap = source.substring(with: NSRange(location: previousEnd, length: match.range.location - previousEnd))
            let charset = source.substring(with: match.range(at: 1))
            let encoding = source.substring(with: match.range(at: 2)).lowercased()
            let text = source.substring(with: match.range(at: 3))
            let decoded = encoding == "b" ? Data(base64Encoded: text) : quotedPrintable(Data(text.replacingOccurrences(of: "_", with: " ").utf8))
            if let decoded {
                if !previousWasEncoded || !gap.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { output += gap }
                output += decodeText(decoded, charset: charset)
                previousWasEncoded = true
            } else {
                output += gap + source.substring(with: match.range)
                previousWasEncoded = false
            }
            previousEnd = NSMaxRange(match.range)
        }
        output += source.substring(from: previousEnd)
        return output
    }

    public static func quotedPrintable(_ data: Data) -> Data {
        let bytes = [UInt8](data)
        var result = Data(), i = 0
        while i < bytes.count {
            if bytes[i] == 61 {
                if i + 2 < bytes.count, bytes[i + 1] == 13, bytes[i + 2] == 10 { i += 3; continue }
                if i + 1 < bytes.count, bytes[i + 1] == 10 { i += 2; continue }
                if i + 2 < bytes.count, let high = hex(bytes[i + 1]), let low = hex(bytes[i + 2]) {
                    result.append(high * 16 + low); i += 3; continue
                }
            }
            result.append(bytes[i]); i += 1
        }
        return result
    }

    private static func parseRawPart(_ data: Data, depth: Int, count: inout Int, root: Bool, into result: inout ParsedMail) throws {
        try checkLimits(depth, &count)
        let (headers, body) = splitHeaders(data)
        if root { result.headers = headers.map { .init(name: $0.name, value: decodeHeader($0.value)) } }
        let type = parameters(header("Content-Type", in: headers) ?? "text/plain")
        let disposition = parameters(header("Content-Disposition", in: headers) ?? "")
        if type.value.hasPrefix("multipart/"), let boundary = type.values["boundary"] {
            for part in multipart(body, boundary: boundary) {
                try parseRawPart(part, depth: depth + 1, count: &count, root: false, into: &result)
            }
            return
        }
        let transfer = header("Content-Transfer-Encoding", in: headers)?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let decoded: Data
        switch transfer {
        case "quoted-printable": decoded = quotedPrintable(body)
        case "base64":
            guard let value = Data(base64Encoded: body, options: .ignoreUnknownCharacters) else { throw GmailError.invalidArgument("Invalid MIME base64 body") }
            decoded = value
        default: decoded = body
        }
        append(data: decoded, mimeType: type.value, charset: type.values["charset"],
               filename: parameter("filename", values: disposition.values) ?? parameter("name", values: type.values),
               disposition: disposition.value, contentID: header("Content-ID", in: headers),
               remoteID: nil, partID: nil, size: decoded.count, into: &result)
    }

    private static func parseAPIPart(_ part: MIMEPart, depth: Int, count: inout Int, into result: inout ParsedMail) throws {
        try checkLimits(depth, &count)
        for child in part.parts ?? [] { try parseAPIPart(child, depth: depth + 1, count: &count, into: &result) }
        guard part.parts?.isEmpty != false else { return }
        let type = parameters(part.header("Content-Type") ?? part.mimeType ?? "text/plain")
        let disposition = parameters(part.header("Content-Disposition") ?? "")
        // Gmail's JSON payload has already decoded MIME content-transfer encoding. Only unwrap base64url.
        let data = try part.body?.data.map(Base64URL.decode)
        append(data: data, mimeType: part.mimeType ?? type.value, charset: type.values["charset"],
               filename: (part.filename?.isEmpty == false ? part.filename : nil) ?? parameter("filename", values: disposition.values) ?? parameter("name", values: type.values),
               disposition: disposition.value, contentID: part.header("Content-ID"),
               remoteID: part.body?.attachmentID, partID: part.partID, size: part.body?.size, into: &result)
    }

    private static func append(data: Data?, mimeType: String, charset: String?, filename: String?, disposition: String,
                               contentID: String?, remoteID: String?, partID: String?, size: Int?, into result: inout ParsedMail) {
        let contentID = contentID?.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t\r\n"))
        if disposition != "attachment", filename == nil, contentID == nil, data == nil, let remoteID,
           ["text/plain", "text/html"].contains(mimeType.lowercased()) {
            result.remoteBodyParts.append(.init(attachmentID: remoteID, mimeType: mimeType, charset: charset, partID: partID))
            return
        }
        if disposition != "attachment", filename == nil, contentID == nil, let data {
            if mimeType.lowercased() == "text/plain" {
                result.plainText = joined(result.plainText, decodeText(data, charset: charset)); return
            }
            if mimeType.lowercased() == "text/html" {
                result.html = joined(result.html, decodeText(data, charset: charset)); return
            }
        }
        // Empty multipart containers and absent bodies are not phantom attachments.
        guard data != nil || remoteID != nil else { return }
        result.attachments.append(.init(filename: filename.map(decodeHeader), mimeType: mimeType, contentID: contentID,
                                        isInline: disposition == "inline" || (contentID != nil && disposition != "attachment"),
                                        data: data, remoteAttachmentID: remoteID, partID: partID, size: size))
    }

    private static func joined(_ previous: String?, _ next: String) -> String { previous.map { $0 + "\n" + next } ?? next }
    private static func checkLimits(_ depth: Int, _ count: inout Int) throws {
        count += 1
        guard depth <= 40, count <= 2000 else { throw GmailError.invalidArgument("MIME nesting/part limit exceeded") }
    }
    private static func header(_ name: String, in headers: [MessageHeader]) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
    private static func splitHeaders(_ data: Data) -> ([MessageHeader], Data) {
        let separator: Range<Data.Index>?
        if let crlf = data.range(of: Data("\r\n\r\n".utf8)) { separator = crlf }
        else { separator = data.range(of: Data("\n\n".utf8)) }
        guard let separator else { return ([], data) }
        let headerData = data[..<separator.lowerBound]
        let text = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) ?? ""
        var unfolded: [String] = []
        for line in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            if (line.hasPrefix(" ") || line.hasPrefix("\t")), !unfolded.isEmpty {
                unfolded[unfolded.count - 1] += " " + line.trimmingCharacters(in: .whitespaces)
            } else { unfolded.append(line) }
        }
        let headers = unfolded.compactMap { line -> MessageHeader? in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return .init(name: String(line[..<colon]), value: line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        return (headers, Data(data[separator.upperBound...]))
    }

    private static func multipart(_ data: Data, boundary: String) -> [Data] {
        guard !boundary.isEmpty, boundary.utf8.count <= 200 else { return [] }
        let bytes = [UInt8](data), marker = [UInt8]("--\(boundary)".utf8)
        var parts: [Data] = [], start: Int?, lineStart = 0
        while lineStart <= bytes.count {
            var lineEnd = lineStart
            while lineEnd < bytes.count, bytes[lineEnd] != 10 { lineEnd += 1 }
            var contentEnd = lineEnd
            if contentEnd > lineStart, bytes[contentEnd - 1] == 13 { contentEnd -= 1 }
            while contentEnd > lineStart, [UInt8(32), 9].contains(bytes[contentEnd - 1]) { contentEnd -= 1 }
            let line = Array(bytes[lineStart..<contentEnd])
            let closing = line == marker + [45, 45]
            if line == marker || closing {
                if let start {
                    var end = lineStart
                    if end > start, bytes[end - 1] == 10 { end -= 1; if end > start, bytes[end - 1] == 13 { end -= 1 } }
                    parts.append(Data(bytes[start..<end]))
                }
                if closing { return parts }
                start = min(bytes.count, lineEnd + 1)
            }
            if lineEnd == bytes.count { break }
            lineStart = lineEnd + 1
        }
        if let start, start < bytes.count { parts.append(Data(bytes[start...])) }
        return parts
    }

    private static func parameters(_ value: String) -> (value: String, values: [String: String]) {
        var pieces: [String] = [], buffer = "", quoted = false, escaped = false
        for character in value {
            if escaped { buffer.append(character); escaped = false; continue }
            if character == "\\", quoted { escaped = true; continue }
            if character == "\"" { quoted.toggle(); continue }
            if character == ";", !quoted { pieces.append(buffer); buffer = "" } else { buffer.append(character) }
        }
        pieces.append(buffer)
        var values: [String: String] = [:]
        for piece in pieces.dropFirst() {
            guard let equal = piece.firstIndex(of: "=") else { continue }
            values[piece[..<equal].trimmingCharacters(in: .whitespaces).lowercased()] = piece[piece.index(after: equal)...].trimmingCharacters(in: .whitespaces)
        }
        return (pieces[0].trimmingCharacters(in: .whitespaces).lowercased(), values)
    }

    private static func parameter(_ key: String, values: [String: String]) -> String? {
        if let extended = values[key + "*"] { return extendedParameter(extended) }
        if values[key + "*0*"] != nil || values[key + "*0"] != nil {
            var parts = "", i = 0, encoded = false
            while let part = values["\(key)*\(i)*"] ?? values["\(key)*\(i)"] {
                encoded = encoded || values["\(key)*\(i)*"] != nil
                parts += part; i += 1
            }
            return encoded ? extendedParameter(parts) : parts
        }
        return values[key]
    }
    private static func extendedParameter(_ value: String) -> String {
        let pieces = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
        let charset = pieces.count == 3 ? String(pieces[0]) : "utf-8"
        let encoded = pieces.count == 3 ? String(pieces[2]) : value
        let bytes = Array(encoded.utf8)
        var data = Data(), i = 0
        while i < bytes.count {
            if bytes[i] == 37, i + 2 < bytes.count, let high = hex(bytes[i + 1]), let low = hex(bytes[i + 2]) {
                data.append(high * 16 + low); i += 3
            } else { data.append(bytes[i]); i += 1 }
        }
        return decodeText(data, charset: charset)
    }
    fileprivate static func decodeText(_ data: Data, charset: String?) -> String {
        if let charset {
            let encoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if encoding != kCFStringEncodingInvalidId,
               let text = String(data: data, encoding: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))) { return text }
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }
    private static func hex(_ value: UInt8) -> UInt8? {
        switch value { case 48...57: value - 48; case 65...70: value - 55; case 97...102: value - 87; default: nil }
    }
}
