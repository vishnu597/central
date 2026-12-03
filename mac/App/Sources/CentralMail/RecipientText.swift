import Foundation

/// Editing a comma-separated recipient field: what's being typed, and completing it.
public enum RecipientText {
    /// The address being typed: whatever follows the last separator.
    public static func partial(_ text: String) -> String {
        let tail = text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "," || $0 == ";" }).last ?? ""
        return tail.trimmingCharacters(in: .whitespaces)
    }

    /// `text` with its partial address replaced by `person`, ready for the next one.
    public static func completing(_ text: String, with person: Person) -> String {
        let head = text.lastIndex(where: { $0 == "," || $0 == ";" }).map { String(text[...$0]) + " " } ?? ""
        // Names with separators or brackets would split the field back apart, so those go in bare.
        let name = person.name.trimmingCharacters(in: .whitespaces)
        let entry = name.isEmpty || name.contains(where: { ",;<>\"".contains($0) }) ? person.email : "\(name) <\(person.email)>"
        return head + entry + ", "
    }
}
