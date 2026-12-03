import CentralCore
import Foundation

/// One entry of `users.settings.sendAs` (the primary address or a send-as alias).
public struct GmailSendAs: Codable, Sendable, Equatable {
    public let sendAsEmail: String
    public let displayName: String?
    public let replyToAddress: String?
    /// HTML signature, as Gmail stores it.
    public let signature: String?
    public let isPrimary: Bool?
    public let isDefault: Bool?
    public let treatAsAlias: Bool?
    /// `accepted` once the alias is verified. Absent on the primary address.
    public let verificationStatus: String?

    public init(sendAsEmail: String, displayName: String? = nil, replyToAddress: String? = nil, signature: String? = nil,
                isPrimary: Bool? = nil, isDefault: Bool? = nil, treatAsAlias: Bool? = nil, verificationStatus: String? = nil) {
        self.sendAsEmail = sendAsEmail
        self.displayName = displayName
        self.replyToAddress = replyToAddress
        self.signature = signature
        self.isPrimary = isPrimary
        self.isDefault = isDefault
        self.treatAsAlias = treatAsAlias
        self.verificationStatus = verificationStatus
    }

    /// Gmail rejects a From it hasn't verified, so unverified aliases aren't offered.
    public var isUsable: Bool { isPrimary == true || verificationStatus == nil || verificationStatus == "accepted" }
}

extension GmailMailProvider {
    public func sendAsIdentities() async throws -> [SendIdentity] {
        let entries = try await mappedSendAs { try await client.sendAs() }
        return Self.identities(entries, accountID: accountID)
    }

    static func identities(_ entries: [GmailSendAs], accountID: AccountID) -> [SendIdentity] {
        entries.filter(\.isUsable).map { entry in
            let signature = entry.signature.map(GmailSignature.plainText(fromHTML:)).flatMap { $0.isEmpty ? nil : $0 }
            return SendIdentity(
                accountID: accountID, address: entry.sendAsEmail, displayName: entry.displayName ?? "",
                replyTo: entry.replyToAddress.flatMap { $0.isEmpty ? nil : $0 }, isPrimary: entry.isPrimary == true,
                isDefault: entry.isDefault == true, providerSignature: signature)
        }
    }

    private func mappedSendAs<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch { throw Self.providerError(error) }
    }
}

/// Gmail signatures are HTML; the composer writes plain text.
public enum GmailSignature {
    public static func plainText(fromHTML html: String) -> String {
        var text = html
        // Line structure first, then drop every remaining tag.
        let breaks = [#"<br\s*/?>"#, #"</p\s*>"#, #"</div\s*>"#, #"</li\s*>"#, #"</tr\s*>"#, #"</h[1-6]\s*>"#]
        for pattern in breaks {
            text = text.replacingOccurrences(of: pattern, with: "\n", options: [.regularExpression, .caseInsensitive])
        }
        text = text.replacingOccurrences(of: #"<(style|script)[^>]*>[\s\S]*?</\1\s*>"#, with: "", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        text = decodeEntities(text)
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            .map { $0.replacingOccurrences(of: "\u{00A0}", with: " ").trimmingCharacters(in: .whitespaces) }
        // Collapse runs of blank lines and trim the ends.
        var result: [String] = []
        for line in lines where !(line.isEmpty && (result.last?.isEmpty ?? true)) { result.append(line) }
        while result.last?.isEmpty == true { result.removeLast() }
        return result.joined(separator: "\n")
    }

    private static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = text
        for (entity, value) in [("&nbsp;", " "), ("&#39;", "'"), ("&apos;", "'"), ("&quot;", "\""), ("&lt;", "<"), ("&gt;", ">")] {
            result = result.replacingOccurrences(of: entity, with: value)
        }
        // Numeric entities (&#8212; &#x2014;).
        let pattern = try! NSRegularExpression(pattern: "&#(x?)([0-9a-fA-F]+);")
        for match in pattern.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed() {
            guard let range = Range(match.range, in: result), let digits = Range(match.range(at: 2), in: result) else { continue }
            let hex = match.range(at: 1).length > 0
            if let value = UInt32(result[digits], radix: hex ? 16 : 10), let scalar = Unicode.Scalar(value) {
                result.replaceSubrange(range, with: String(Character(scalar)))
            }
        }
        return result.replacingOccurrences(of: "&amp;", with: "&")
    }
}
