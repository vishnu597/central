import CentralMail
import Foundation
import Observation

/// The user's snippets, saved to user defaults on every change.
@MainActor @Observable
final class SnippetStore {
    private(set) var library: SnippetLibrary
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        library = SnippetLibrary.load(from: defaults)
    }

    var snippets: [Snippet] { library.snippets }

    func problem(with snippet: Snippet) -> String? { library.problem(with: snippet) }

    /// Saves `snippet`, or returns why it can't be saved.
    @discardableResult
    func save(_ snippet: Snippet) -> String? {
        if let problem = library.problem(with: snippet) { return problem }
        library.upsert(snippet)
        library.save(to: defaults)
        return nil
    }

    func remove(_ id: Snippet.ID) {
        library.remove(id)
        library.save(to: defaults)
    }
}
