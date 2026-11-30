import CentralDesign
import CentralMail
import SwiftUI

/// "When?" for snooze and Send later. Number keys pick a preset; the last row opens a
/// custom date and time.
struct SchedulePickerView: View {
    @Environment(AppModel.self) private var model
    let picker: SchedulePicker

    var body: some View {
        ZStack(alignment: .top) {
            Palette.scrim
                .contentShape(.rect)
                .onTapGesture { model.closeSchedulePicker() }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Space.m) {
                    Icon(picker.isSendLater ? .outbox : .snoozed, size: 13).foregroundStyle(Palette.marigoldInk)
                    Text(picker.title).font(TypeScale.title).foregroundStyle(Palette.ink)
                    Spacer()
                    Keycap("esc")
                }
                .padding(.horizontal, Space.l)
                .frame(height: 48)
                Rectangle().fill(Palette.rule).frame(height: 1)
                VStack(spacing: 1) {
                    ForEach(Array(picker.choices.enumerated()), id: \.element.preset) { i, choice in
                        row(i, title: choice.preset.title(), detail: Formatting.later(choice.date))
                    }
                    row(picker.choices.count, title: "Pick date & time…", detail: nil)
                }
                .padding(Space.s)
                if picker.isCustom {
                    customPicker
                }
                if let problem = picker.problem {
                    Text(problem).font(TypeScale.caption).foregroundStyle(Palette.brick)
                        .padding(.horizontal, Space.l).padding(.bottom, Space.s)
                }
                if picker.isSendLater {
                    Text(AppModel.scheduledSendCaveat)
                        .font(TypeScale.caption)
                        .foregroundStyle(Palette.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, Space.l)
                        .padding(.vertical, Space.m)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Palette.sunken.opacity(0.5))
                        .topRule()
                }
            }
            .frame(width: 420)
            .fixedSize(horizontal: false, vertical: true)
            .clipShape(.central(Radius.xl))
            .raisedSurface(radius: Radius.xl)
            .padding(.top, 130)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(picker.title)
        .accessibilityAddTraits(.isModal)
    }

    private func row(_ i: Int, title: String, detail: String?) -> some View {
        HStack(spacing: Space.m) {
            Keycap("\(i + 1)")
            Text(title).font(i == picker.index ? TypeScale.bodyMedium : TypeScale.body).foregroundStyle(Palette.ink)
            Spacer(minLength: Space.s)
            if let detail {
                Text(detail).font(TypeScale.mono).foregroundStyle(Palette.inkTertiary)
            }
        }
        .padding(.horizontal, Space.m)
        .frame(height: 34)
        .background(CursorRowBackground(RowState(isCursor: i == picker.index)))
        .contentShape(.rect)
        .onTapGesture { model.schedulePickerChoose(i) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private var customPicker: some View {
        HStack(spacing: Space.m) {
            DatePicker("", selection: Binding(
                get: { model.schedulePicker?.customDate ?? .now },
                set: { model.schedulePicker?.customDate = $0; model.schedulePicker?.problem = nil }),
                in: Date.now..., displayedComponents: [.date, .hourAndMinute])
                .labelsHidden()
                .datePickerStyle(.field)
                .accessibilityLabel("Date and time")
            Spacer()
            Button {
                model.schedulePickerChoose()
            } label: {
                HStack(spacing: 6) {
                    Text(picker.isSendLater ? "Schedule" : "Snooze")
                    KeyCombo(["return"], emphasized: true)
                }
            }
            .buttonStyle(.central(.primary))
        }
        .padding(.horizontal, Space.l)
        .padding(.bottom, Space.m)
    }
}

// MARK: - Scheduled mailbox

/// The Scheduled mailbox: outbox messages waiting for their Send later time.
struct ScheduledListView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Text("Scheduled").font(TypeScale.place).foregroundStyle(Palette.ink).accessibilityAddTraits(.isHeader)
                Text("This Mac").font(TypeScale.caption).foregroundStyle(Palette.inkTertiary)
                Spacer()
                Text(Formatting.count(model.scheduledItems.count)).font(TypeScale.mono).foregroundStyle(Palette.inkTertiary)
            }
            .padding(.leading, model.sidebarVisible ? Space.l : Metrics.trafficLightsWidth + Space.s)
            .padding(.trailing, Space.l)
            .padding(.top, 15)
            .padding(.bottom, Space.m)
            Banner(icon: .outbox, title: "Sends from this Mac.", message: AppModel.scheduledSendCaveat)
            if model.scheduledItems.isEmpty {
                EmptyState(title: "Nothing scheduled",
                           message: "In the composer, choose Send later to pick when a message goes out.",
                           hints: [("Send later", ["shift", "cmd", "return"])])
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(model.scheduledItems) { item in
                            ScheduledRow(item: item, isCursor: item.id == model.scheduledCursorItem?.id)
                        }
                    }
                    .padding(.horizontal, Space.xs)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Palette.canvas)
        .task { await model.refreshScheduled() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Scheduled messages")
    }
}

private struct ScheduledRow: View {
    @Environment(AppModel.self) private var model
    let item: OutboxItem
    let isCursor: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(item.draft.to.isEmpty ? "No recipients" : "To: " + item.draft.to.joined(separator: ", "))
                    .font(TypeScale.bodyMedium).foregroundStyle(Palette.ink).lineLimit(1)
                Spacer(minLength: Space.xs)
                Icon(.outbox, size: 10).foregroundStyle(Palette.marigoldInk)
                Text(when).font(TypeScale.mono).foregroundStyle(Palette.marigoldInk).fixedSize()
            }
            Text(item.draft.subject.isEmpty ? "(No subject)" : item.draft.subject)
                .font(TypeScale.callout).foregroundStyle(Palette.inkSecondary).lineLimit(1)
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CursorRowBackground(RowState(isCursor: isCursor, paneFocused: model.focusedPane != .sidebar)))
        .contentShape(.rect)
        .onTapGesture { model.scheduledCursor = item.id; model.focus(.list) }
        .onTapGesture(count: 2) { model.editScheduled(item.id) }
        .contextMenu {
            Button("Edit") { model.editScheduled(item.id) }
            Button("Cancel send") { model.cancelScheduled(item.id) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCursor ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction(named: "Edit") { model.editScheduled(item.id) }
        .accessibilityAction(named: "Cancel send") { model.cancelScheduled(item.id) }
    }

    private var when: String {
        switch item.state {
        case .scheduledLater(let at): Formatting.later(at)
        case .sending: "Sending"
        case .queued: "Waiting"
        case .failed: "Failed"
        default: ""
        }
    }
}

/// The reader pane in the Scheduled mailbox.
struct ScheduledDetailView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let item = model.scheduledCursorItem {
            VStack(alignment: .leading, spacing: Space.m) {
                Text(item.draft.subject.isEmpty ? "(No subject)" : item.draft.subject)
                    .font(TypeScale.place).foregroundStyle(Palette.ink)
                if case .scheduledLater(let at) = item.state {
                    Text("Sends \(Formatting.later(at))").font(TypeScale.callout).foregroundStyle(Palette.marigoldInk)
                }
                Text("To: " + item.draft.to.joined(separator: ", ")).font(TypeScale.callout).foregroundStyle(Palette.inkSecondary)
                if !item.draft.cc.isEmpty {
                    Text("Cc: " + item.draft.cc.joined(separator: ", ")).font(TypeScale.callout).foregroundStyle(Palette.inkSecondary)
                }
                HStack(spacing: Space.s) {
                    Button { model.editScheduled(item.id) } label: {
                        HStack(spacing: 6) { Text("Edit"); KeyCombo(["return"]) }
                    }
                    .buttonStyle(.central(.primary))
                    Button { model.cancelScheduled(item.id) } label: {
                        HStack(spacing: 6) { Text("Cancel send"); KeyCombo(["#"]) }
                    }
                    .buttonStyle(.central(.quiet))
                }
                Rectangle().fill(Palette.rule).frame(height: 1)
                ScrollView {
                    Text(item.draft.body)
                        .font(.system(size: TypeScale.readingCSSSize))
                        .foregroundStyle(Palette.ink)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(Space.xl)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Palette.canvas)
        } else {
            Palette.canvas
        }
    }
}

// MARK: - Snippets

/// ⌘J in the composer: type to filter, ↑↓ to choose, ↩ to insert.
struct SnippetPickerView: View {
    @Environment(AppModel.self) private var model
    @Bindable var composer: ComposerModel
    @FocusState private var focused: Bool

    var body: some View {
        let matches = model.snippets.library.matching(composer.snippetPicker?.query ?? "")
        let index = composer.snippetPicker?.index ?? 0
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.s) {
                Icon(.drafts, size: 11).foregroundStyle(Palette.marigoldInk)
                TextField("", text: Binding(
                    get: { composer.snippetPicker?.query ?? "" },
                    set: { composer.snippetPicker?.query = $0; composer.snippetPicker?.index = 0 }),
                    prompt: Text("Insert a snippet").foregroundStyle(Palette.inkTertiary))
                    .textFieldStyle(.plain)
                    .font(TypeScale.body)
                    .focused($focused)
                    .accessibilityLabel("Snippet")
                Keycap("esc")
            }
            .padding(.horizontal, Space.m)
            .frame(height: 38)
            Rectangle().fill(Palette.rule).frame(height: 1)
            if matches.isEmpty {
                VStack(alignment: .leading, spacing: Space.s) {
                    Text(model.snippets.snippets.isEmpty ? "No snippets yet." : "No snippet matches.")
                        .font(TypeScale.callout).foregroundStyle(Palette.inkSecondary)
                    Button("Manage snippets…") { model.openSnippetSettings() }
                        .buttonStyle(.central(.quiet, size: .small))
                }
                .padding(Space.m)
            } else {
                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { i, snippet in
                            HStack(spacing: Space.m) {
                                Text(snippet.name).font(i == index ? TypeScale.bodyMedium : TypeScale.body).foregroundStyle(Palette.ink)
                                    .lineLimit(1)
                                Text(snippet.body.replacingOccurrences(of: "\n", with: " "))
                                    .font(TypeScale.caption).foregroundStyle(Palette.inkTertiary).lineLimit(1)
                                Spacer(minLength: Space.s)
                                if !snippet.trigger.isEmpty {
                                    Text(snippet.trigger).font(TypeScale.mono).foregroundStyle(Palette.inkTertiary)
                                }
                            }
                            .padding(.horizontal, Space.m)
                            .frame(height: 30)
                            .background(CursorRowBackground(RowState(isCursor: i == index)))
                            .contentShape(.rect)
                            .onTapGesture { composer.insert(snippet) }
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(.isButton)
                        }
                    }
                    .padding(Space.xs)
                }
                .frame(maxHeight: 200)
            }
        }
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .clipShape(.central(Radius.l))
        .raisedSurface(radius: Radius.l)
        .onAppear { focused = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Snippets")
    }
}

/// Settings window (⌘,).
struct SettingsView: View {
    var body: some View {
        TabView {
            SnippetSettingsView()
                .tabItem { Label("Snippets", systemImage: "text.quote") }
        }
        .frame(width: 640, height: 420)
    }
}

private struct SnippetSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: Snippet.ID?
    @State private var editing = Snippet(name: "", body: "")
    @State private var problem: String?

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: $selection) {
                    ForEach(model.snippets.snippets) { snippet in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(snippet.name.isEmpty ? "Untitled" : snippet.name)
                            if !snippet.trigger.isEmpty { Text(snippet.trigger).font(.caption.monospaced()).foregroundStyle(.secondary) }
                        }
                        .tag(snippet.id)
                    }
                }
                HStack {
                    Button { newSnippet() } label: { Image(systemName: "plus") }
                        .accessibilityLabel("New snippet")
                    Button { deleteSelected() } label: { Image(systemName: "minus") }
                        .disabled(selection == nil)
                        .accessibilityLabel("Delete snippet")
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(6)
            }
            .frame(width: 200)
            Divider()
            Form {
                TextField("Name", text: $editing.name)
                TextField("Trigger", text: $editing.trigger, prompt: Text(";sig"))
                Text("Type the trigger in a message to insert the snippet. Or press ⌘J in the composer to pick one.")
                    .font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $editing.body)
                    .font(.body)
                    .frame(minHeight: 160)
                    .accessibilityLabel("Snippet text")
                if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button("Save") { problem = model.snippets.save(editing); if problem == nil { selection = editing.id } }
                        .keyboardShortcut("s", modifiers: .command)
                }
            }
            .formStyle(.grouped)
        }
        .onChange(of: selection) { _, id in
            problem = nil
            if let id, let snippet = model.snippets.snippets.first(where: { $0.id == id }) { editing = snippet }
        }
        .onAppear {
            if let first = model.snippets.snippets.first { selection = first.id; editing = first } else { newSnippet() }
        }
    }

    private func newSnippet() {
        selection = nil
        problem = nil
        editing = Snippet(name: "", body: "")
    }

    private func deleteSelected() {
        guard let selection else { return }
        model.snippets.remove(selection)
        newSnippet()
    }
}
