import Foundation

/// Reusable text the composer can insert from the snippet picker, or by typing its trigger
/// (e.g. `;sig`). Stored on this Mac only.
public struct Snippet: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var body: String
    /// Typed in the composer to expand the snippet in place. Empty = picker only.
    public var trigger: String

    public init(id: UUID = UUID(), name: String, body: String, trigger: String = "") {
        self.id = id
        self.name = name
        self.body = body
        self.trigger = trigger
    }
}

/// The user's snippets. Persisted as JSON in user defaults.
public struct SnippetLibrary: Codable, Hashable, Sendable {
    public var snippets: [Snippet]

    public init(snippets: [Snippet] = []) { self.snippets = snippets }

    public static let defaultsKey = "CentralSnippets"

    public static func load(from defaults: UserDefaults = .standard) -> SnippetLibrary {
        guard let data = defaults.data(forKey: defaultsKey),
              let library = try? JSONDecoder().decode(SnippetLibrary.self, from: data) else { return SnippetLibrary() }
        return library
    }

    public func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    public mutating func upsert(_ snippet: Snippet) {
        if let i = snippets.firstIndex(where: { $0.id == snippet.id }) { snippets[i] = snippet } else { snippets.append(snippet) }
    }

    public mutating func remove(_ id: Snippet.ID) {
        snippets.removeAll { $0.id == id }
    }

    /// Why `snippet` can't be saved as is, or `nil` when it's fine.
    public func problem(with snippet: Snippet) -> String? {
        if snippet.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Give the snippet a name." }
        let trigger = snippet.trigger
        guard !trigger.isEmpty else { return nil }
        if trigger.contains(where: \.isWhitespace) { return "A trigger can't contain spaces." }
        if trigger.count < 2 { return "Use at least two characters for a trigger, like ;sig." }
        for other in snippets where other.id != snippet.id && !other.trigger.isEmpty {
            if other.trigger == trigger { return "“\(other.name)” already uses \(trigger)." }
            // Triggers expand as soon as they're typed, so one can't start another.
            if other.trigger.hasPrefix(trigger) || trigger.hasPrefix(other.trigger) {
                return "\(trigger) overlaps with \(other.trigger) (“\(other.name)”). Pick a trigger that isn't the start of another."
            }
        }
        return nil
    }

    /// Snippets for the picker, best match first: name prefix, then trigger, then anywhere.
    public func matching(_ query: String) -> [Snippet] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return snippets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
        return snippets.compactMap { s -> (Snippet, Int)? in
            let name = s.name.lowercased()
            if name.hasPrefix(q) { return (s, 0) }
            if !s.trigger.isEmpty, s.trigger.lowercased().hasPrefix(q) || s.trigger.lowercased().dropFirst().hasPrefix(q) { return (s, 1) }
            if name.split(separator: " ").contains(where: { $0.hasPrefix(q) }) { return (s, 2) }
            if name.contains(q) || s.body.lowercased().contains(q) { return (s, 3) }
            return nil
        }
        .sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0.name.localizedStandardCompare($1.0.name) == .orderedAscending }
        .map(\.0)
    }
}

/// Expands a snippet trigger the moment its last character is typed.
public enum SnippetExpander {
    public struct Expansion: Equatable, Sendable {
        public var snippet: Snippet
        /// The trigger's range in the edited text.
        public var range: Range<String.Index>
        /// The edited text with the trigger replaced by the snippet body.
        public var text: String

        /// `range` in UTF-16 units, for `NSTextView.insertText(_:replacementRange:)`.
        public func replacementRange(in edited: String) -> NSRange { NSRange(range, in: edited) }
    }

    /// Compares the text before and after one edit. If the edit typed a single character that
    /// completes a trigger standing on its own (start of text, or after a non-alphanumeric
    /// character), returns the expansion. Pastes and deletions never expand.
    public static func expansion(old: String, new: String, snippets: [Snippet]) -> Expansion? {
        guard new.count == old.count + 1 else { return nil }
        var o = old.startIndex, n = new.startIndex
        while o < old.endIndex, old[o] == new[n] {
            old.formIndex(after: &o)
            new.formIndex(after: &n)
        }
        let end = new.index(after: n) // just past the inserted character
        guard old[o...] == new[end...] else { return nil }
        let typed = new[..<end]
        let candidates = snippets.filter { !$0.trigger.isEmpty }.sorted { $0.trigger.count > $1.trigger.count }
        for snippet in candidates where typed.hasSuffix(snippet.trigger) {
            let start = new.index(end, offsetBy: -snippet.trigger.count)
            if start > new.startIndex {
                let before = new[new.index(before: start)]
                if before.isLetter || before.isNumber { continue }
            }
            var text = new
            text.replaceSubrange(start..<end, with: snippet.body)
            return Expansion(snippet: snippet, range: start..<end, text: text)
        }
        return nil
    }
}
