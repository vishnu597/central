import AppKit
import CentralMail
import Observation
import UniformTypeIdentifiers

/// One open draft. Saves itself shortly after every change so a draft is never
/// lost to a crash, a closed window or a dropped connection.
@MainActor @Observable
final class ComposerModel: Identifiable {
    enum SaveState: Equatable {
        case unsaved
        case saving
        case saved(Date)
        case failed
    }

    let data: any MailboxDataSource
    var draft: ComposeDraft { didSet { if draft != oldValue, !applyingRemote { scheduleSave() } } }
    var toText: String
    var ccText: String
    var bccText: String
    var showCc: Bool
    var showBcc: Bool
    var saveState: SaveState = .unsaved
    /// The server copy (Gmail/Outlook Drafts). `nil` until the first save reports back.
    var serverState: DraftSyncState?
    var problem: String?
    /// The send-as identity whose signature is in the body.
    private(set) var identity: SendIdentity?
    let autocomplete: RecipientAutocomplete
    /// Local autosave debounce. Every save is durable on this Mac before it's acknowledged;
    /// the server copy follows in the background.
    static let autosaveDelay: Duration = .seconds(1)

    nonisolated var id: DraftID { draftID }
    private let draftID: DraftID
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var applyingRemote = false

    init(draft: ComposeDraft, data: any MailboxDataSource, identity: SendIdentity? = nil) {
        self.draft = draft
        self.data = data
        self.draftID = draft.id
        self.identity = identity
        self.toText = draft.to.joined(separator: ", ")
        self.ccText = draft.cc.joined(separator: ", ")
        self.bccText = draft.bcc.joined(separator: ", ")
        self.showCc = !draft.cc.isEmpty
        self.showBcc = !draft.bcc.isEmpty
        self.autocomplete = RecipientAutocomplete(data: data)
    }

    /// Switches the From (account and/or alias), swapping the signature in the body.
    func setFrom(_ new: SendIdentity) {
        let old = identity?.signature ?? ""
        identity = new
        draft.fromAccountID = new.accountID
        draft.fromAddress = new.isPrimary ? nil : new.address
        draft.body = ComposeSignature.swap(in: draft.body, from: old, to: new.signature)
    }

    func text(for field: RecipientField) -> String {
        switch field {
        case .to: toText
        case .cc: ccText
        case .bcc: bccText
        }
    }

    func setText(_ text: String, for field: RecipientField) {
        switch field {
        case .to: toText = text
        case .cc: ccText = text
        case .bcc: bccText = text
        }
    }

    /// Looks up people for the address being typed in `field`.
    func recipientEdited(_ field: RecipientField) {
        let entered = Set((Self.addresses(toText) + Self.addresses(ccText) + Self.addresses(bccText))
            .compactMap { EmailAddress.parse($0)?.address.lowercased() })
        autocomplete.update(field: field, text: text(for: field), excluding: entered)
    }

    /// Replaces the partial address with the highlighted suggestion.
    func acceptSuggestion(_ person: Person? = nil) {
        guard let field = autocomplete.field, let person = person ?? autocomplete.selected else { return }
        setText(RecipientText.completing(text(for: field), with: person), for: field)
        autocomplete.clear()
        commitRecipients()
    }

    /// A reopened draft starts out saved.
    convenience init(resuming draft: ComposeDraft, data: any MailboxDataSource, identity: SendIdentity? = nil) {
        self.init(draft: draft, data: data, identity: identity)
        saveState = .saved(.now)
    }

    /// Edits made here that aren't saved on this Mac yet.
    var hasUnsavedEdits: Bool {
        switch saveState {
        case .unsaved, .saving, .failed: !draft.isEmpty
        case .saved: false
        }
    }

    /// Shows a newer version of this draft (edited on another device) without echoing it back.
    func replaceContent(_ newer: ComposeDraft) {
        applyingRemote = true
        draft = newer
        applyingRemote = false
        toText = newer.to.joined(separator: ", ")
        ccText = newer.cc.joined(separator: ", ")
        bccText = newer.bcc.joined(separator: ", ")
        showCc = showCc || !newer.cc.isEmpty || !newer.bcc.isEmpty
        showBcc = showBcc || !newer.bcc.isEmpty
        saveState = .saved(.now)
    }

    var title: String {
        switch draft.mode {
        case .new: "New message"
        case .reply: "Reply"
        case .replyAll: "Reply all"
        case .forward: "Forward"
        }
    }

    /// Recipient fields are edited as text and parsed into addresses.
    func commitRecipients() {
        draft.to = Self.addresses(toText)
        draft.cc = Self.addresses(ccText)
        draft.bcc = Self.addresses(bccText)
        if !draft.to.isEmpty || !draft.cc.isEmpty || !draft.bcc.isEmpty { problem = nil }
    }

    static func addresses(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    func addAttachments() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Attach"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            draft.attachments.append(ComposeAttachment(filename: url.lastPathComponent, byteCount: size, fileURL: url))
        }
    }

    func removeAttachment(_ id: UUID) {
        draft.attachments.removeAll { $0.id == id }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveState = .unsaved
        saveTask = Task {
            try? await Task.sleep(for: Self.autosaveDelay)
            guard !Task.isCancelled else { return }
            await save()
        }
    }

    func flushSave() {
        saveTask?.cancel()
        Task { await save() }
    }

    func cancelAutosave() { saveTask?.cancel() }

    /// Closing the composer: save what's there, then let the data source know it's closed.
    func finish() {
        saveTask?.cancel()
        let id = draftID, data = data
        Task {
            await save()
            await data.draftClosed(id)
        }
    }

    private func save() async {
        guard !draft.isEmpty else { return }
        saveState = .saving
        do {
            let at = try await data.saveDraft(draft)
            saveState = .saved(at)
        } catch {
            saveState = .failed
        }
    }
}

enum RecipientField: Hashable, Sendable { case to, cc, bcc }

/// Suggestions for the address being typed in a recipient field. Lookups run on the data
/// source's actor (an FTS prefix probe in the live store); only results land here.
@MainActor @Observable
final class RecipientAutocomplete {
    private(set) var field: RecipientField?
    private(set) var suggestions: [Person] = []
    var index = 0
    @ObservationIgnored private let data: any MailboxDataSource
    @ObservationIgnored private var lookup: Task<Void, Never>?

    init(data: any MailboxDataSource) { self.data = data }

    var isVisible: Bool { field != nil && !suggestions.isEmpty }
    var selected: Person? { suggestions.indices.contains(index) ? suggestions[index] : nil }

    func update(field: RecipientField, text: String, excluding entered: Set<String>) {
        lookup?.cancel()
        let term = RecipientText.partial(text)
        guard !term.isEmpty else { clear(); return }
        let data = data
        lookup = Task {
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled else { return }
            let found = await data.contactSuggestions(term, limit: 8).filter { !entered.contains($0.email.lowercased()) }
            guard !Task.isCancelled else { return }
            self.field = found.isEmpty ? nil : field
            self.suggestions = found
            self.index = 0
        }
    }

    func move(_ delta: Int) {
        guard !suggestions.isEmpty else { return }
        index = (index + delta + suggestions.count) % suggestions.count
    }

    func clear() {
        lookup?.cancel()
        field = nil
        suggestions = []
        index = 0
    }
}
