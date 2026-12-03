import AppKit
import CentralDesign
import CentralMail
import SwiftUI

/// The "when?" sheet shared by snooze (`h`) and Send later (⇧⌘↩): a few presets with
/// number keys, plus a custom date and time.
struct SchedulePicker {
    enum Purpose {
        case snooze([ConversationKey])
        case sendLater(ComposerModel)
    }

    var purpose: Purpose
    var choices: [(preset: SchedulePreset, date: Date)]
    /// Row under the cursor; `choices.count` is the custom row.
    var index = 0
    var isCustom = false
    var customDate: Date
    var problem: String?

    init(purpose: Purpose, now: Date = .now, calendar: Calendar = .current) {
        self.purpose = purpose
        let presets = if case .snooze = purpose { SchedulePreset.snoozeChoices } else { SchedulePreset.sendLaterChoices }
        choices = SchedulePreset.available(presets, now: now, calendar: calendar).map { (preset: $0.0, date: $0.1) }
        customDate = choices.first?.date ?? now.addingTimeInterval(3_600)
    }

    var title: String {
        switch purpose {
        case .snooze(let ids): ids.count == 1 ? "Snooze until" : "Snooze \(ids.count) conversations until"
        case .sendLater: "Send later"
        }
    }

    var rowCount: Int { choices.count + 1 }
    var isSendLater: Bool { if case .sendLater = purpose { true } else { false } }
}

extension AppModel {
    /// What scheduled sends depend on, said the same way everywhere it's shown.
    static let scheduledSendCaveat = "Sends only while this Mac is awake and online with Central open. If it isn't at that time, it sends as soon as it next is."

    var isScheduledScope: Bool { scope == .unified(.scheduled) && !isSearching }

    var isSnoozedScope: Bool {
        switch scope {
        case .unified(let role): role == .snoozed
        case .mailbox(let a, let id): mailbox(a, id)?.role == .snoozed
        }
    }

    var scheduledCursorItem: OutboxItem? {
        scheduledItems.first { $0.id == scheduledCursor } ?? scheduledItems.first
    }

    // MARK: Picker

    func openSnoozePicker() {
        let ids = targets.map(\.id)
        guard !ids.isEmpty else { return }
        paletteVisible = false
        schedulePicker = SchedulePicker(purpose: .snooze(ids))
    }

    func openSendLaterPicker(_ composer: ComposerModel) {
        composer.commitRecipients()
        guard !composer.draft.to.isEmpty || !composer.draft.cc.isEmpty else {
            composer.problem = "Add at least one recipient."
            return
        }
        paletteVisible = false
        schedulePicker = SchedulePicker(purpose: .sendLater(composer))
    }

    func closeSchedulePicker() { schedulePicker = nil }

    func schedulePickerMove(_ delta: Int) {
        guard var picker = schedulePicker, !picker.isCustom else { return }
        picker.index = min(max(picker.index + delta, 0), picker.rowCount - 1)
        schedulePicker = picker
    }

    /// Return, a click, or a number key on a row.
    func schedulePickerChoose(_ index: Int? = nil) {
        guard var picker = schedulePicker else { return }
        if picker.isCustom { return confirmSchedule(picker.customDate) }
        let i = index ?? picker.index
        if picker.choices.indices.contains(i) { return confirmSchedule(picker.choices[i].date) }
        if i == picker.choices.count {
            picker.index = i
            picker.isCustom = true
            schedulePicker = picker
        }
    }

    func confirmSchedule(_ date: Date) {
        guard let picker = schedulePicker else { return }
        guard date > .now.addingTimeInterval(30) else {
            schedulePicker?.problem = "Pick a time in the future."
            return
        }
        schedulePicker = nil
        switch picker.purpose {
        case .snooze(let ids):
            perform(.snooze(until: date), on: ids, label: "Snoozed until \(Formatting.later(date))")
        case .sendLater(let composer):
            sendLater(composer, at: date)
        }
    }

    // MARK: Send later

    func sendLater(_ composer: ComposerModel, at date: Date) {
        let draft = composer.draft
        composer.cancelAutosave()
        withMotion(.present) { self.composer = nil }
        outbox[draft.id] = OutboxItem(draft: draft, state: .scheduledLater(at: date))
        let key = "send-\(draft.id.raw)"
        showToast(key: key, message: "Scheduled for \(Formatting.later(date))", detail: Self.scheduledSendCaveat, tone: .success,
                  action: ToastAction("Undo", key: "z") { [weak self] in self?.editScheduled(draft.id) }, lifetime: 6)
        Task {
            do {
                try await data.scheduleSend(draft, at: date)
            } catch {
                outbox[draft.id] = nil
                showToast(key: key, message: "Couldn't schedule “\(draft.subject.isEmpty ? "(No subject)" : draft.subject)”",
                          detail: error.localizedDescription, tone: .failure, lifetime: 8)
                self.composer = ComposerModel(draft: draft, data: data)
            }
            await refreshScheduled()
        }
    }

    func refreshScheduled() async {
        let items = await data.scheduledSends()
        scheduledItems = items
        if !items.contains(where: { $0.id == scheduledCursor }) { scheduledCursor = items.first?.id }
    }

    func moveScheduledCursor(_ delta: Int) {
        guard !scheduledItems.isEmpty else { return }
        let i = scheduledItems.firstIndex { $0.id == scheduledCursor } ?? -1
        scheduledCursor = scheduledItems[min(max(i + delta, 0), scheduledItems.count - 1)].id
    }

    /// Takes a scheduled message back and opens it in the composer. Sending or scheduling it
    /// again reuses the same outbox message, so it can't go out twice.
    func editScheduled(_ id: DraftID) {
        dismissToast(key: "send-\(id.raw)")
        Task {
            guard let draft = await data.cancelScheduledSend(id) else {
                showToast(key: "send-\(id.raw)", message: "Too late to change it", detail: "It's already on its way.", lifetime: 4)
                return
            }
            outbox[id] = nil
            if let open = composer, !open.draft.isEmpty { open.flushSave() }
            composer = ComposerModel(draft: draft, data: data)
            await refreshScheduled()
        }
    }

    /// Cancels a scheduled message outright (with Undo, which schedules it again).
    func cancelScheduled(_ id: DraftID) {
        guard let item = scheduledItems.first(where: { $0.id == id }) else { return }
        let when: Date? = if case .scheduledLater(let at) = item.state { at } else { nil }
        Task {
            guard let draft = await data.cancelScheduledSend(id) else {
                showToast(key: "send-\(id.raw)", message: "Too late to cancel", detail: "It's already on its way.", lifetime: 4)
                return
            }
            await data.discardDraft(draft.id)
            outbox[id] = nil
            await refreshScheduled()
            showToast(key: "send-\(id.raw)", message: "Scheduled send cancelled", detail: draft.subject.isEmpty ? nil : draft.subject,
                      action: when.map { at in ToastAction("Undo", key: "z") { [weak self] in self?.reschedule(draft, at: at) } },
                      countdown: Motion.undoWindow)
        }
    }

    private func reschedule(_ draft: ComposeDraft, at date: Date) {
        dismissToast(key: "send-\(draft.id.raw)")
        Task {
            try? await data.scheduleSend(draft, at: max(date, .now.addingTimeInterval(60)))
            await refreshScheduled()
        }
    }

    // MARK: Snippets

    func openSnippetSettings() {
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        NSApp.activate()
    }
}
