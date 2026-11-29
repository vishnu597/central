import Foundation

/// Where the signature goes in a plain-text body, and how it's swapped when the From
/// changes. Pure, so the composer's behavior is unit-tested without UI.
public enum ComposeSignature {
    /// The standard "-- " delimiter line, then the signature.
    public static func block(_ signature: String) -> String {
        let trimmed = signature.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "" : "-- \n" + trimmed
    }

    /// A new message or reply: room to type, then the signature, then anything already in
    /// the body (a forwarded message).
    public static func insert(_ signature: String, into body: String) -> String {
        let block = block(signature)
        guard !block.isEmpty else { return body }
        return "\n\n" + block + (body.isEmpty ? "" : "\n" + body)
    }

    /// Replaces the signature that was inserted for the old From with the new one. If the
    /// user edited the old signature it's left alone (and the new one isn't added), so
    /// nothing they wrote is lost.
    public static func swap(in body: String, from old: String, to new: String) -> String {
        let oldBlock = block(old), newBlock = block(new)
        guard oldBlock != newBlock else { return body }
        if oldBlock.isEmpty {
            // No signature before: add one where a new message would have it.
            guard !newBlock.isEmpty else { return body }
            if let forwarded = body.range(of: forwardMarker) {
                var result = body
                result.insert(contentsOf: newBlock + "\n", at: forwarded.lowerBound)
                return result
            }
            return body.hasSuffix("\n") || body.isEmpty ? body + "\n" + newBlock : body + "\n\n" + newBlock
        }
        guard let range = wholeBlock(oldBlock, in: body) else { return body }
        var result = body
        if newBlock.isEmpty {
            // Drop the block and the line break that introduced it.
            var lower = range.lowerBound
            if lower > result.startIndex, result[result.index(before: lower)] == "\n" { lower = result.index(before: lower) }
            var upper = range.upperBound
            if upper < result.endIndex, result[upper] == "\n", lower == range.lowerBound { upper = result.index(after: upper) }
            result.removeSubrange(lower..<upper)
        } else {
            result.replaceSubrange(range, with: newBlock)
        }
        return result
    }

    /// The last occurrence of `block` that ends at a line end (so "-- \nMaya" doesn't match an
    /// edited "-- \nMaya Chen").
    private static func wholeBlock(_ block: String, in body: String) -> Range<String.Index>? {
        var searchEnd = body.endIndex
        while let range = body.range(of: block, options: .backwards, range: body.startIndex..<searchEnd) {
            if range.upperBound == body.endIndex || body[range.upperBound] == "\n" { return range }
            searchEnd = body.index(before: range.upperBound)
        }
        return nil
    }

    /// The header line `AppModel` writes above a forwarded message.
    public static let forwardMarker = "—— Forwarded message ——"
}
