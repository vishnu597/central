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
    var draft: ComposeDraft { didSet { if draft != oldValue { scheduleSave() } } }
    var toText: String
    var ccText: String
    var showCc: Bool
    var saveState: SaveState = .unsaved
    var problem: String?

    nonisolated var id: DraftID { draftID }
    private let draftID: DraftID
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    init(draft: ComposeDraft, data: any MailboxDataSource) {
        self.draft = draft
        self.data = data
        self.draftID = draft.id
        self.toText = draft.to.joined(separator: ", ")
        self.ccText = draft.cc.joined(separator: ", ")
        self.showCc = !draft.cc.isEmpty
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
        if !draft.to.isEmpty { problem = nil }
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
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            await save()
        }
    }

    func flushSave() {
        saveTask?.cancel()
        Task { await save() }
    }

    func cancelAutosave() { saveTask?.cancel() }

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
