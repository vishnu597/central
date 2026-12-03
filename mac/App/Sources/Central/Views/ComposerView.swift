import CentralDesign
import CentralMail
import SwiftUI

struct ComposerView: View {
    @Environment(AppModel.self) private var model
    @Bindable var composer: ComposerModel
    @FocusState private var field: Field?

    enum Field: Hashable { case to, cc, bcc, subject, body }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Palette.rule).frame(height: 1)
            fromRow
            fieldRow("To", text: $composer.toText, field: .to) {
                if !composer.showCc {
                    Button("Cc") { composer.showCc = true; field = .cc }
                        .buttonStyle(.central(.quiet, size: .small))
                        .foregroundStyle(Palette.inkSecondary)
                }
                if !composer.showBcc {
                    Button("Bcc") { composer.showBcc = true; field = .bcc }
                        .buttonStyle(.central(.quiet, size: .small))
                        .foregroundStyle(Palette.inkSecondary)
                }
            }
            if composer.showCc {
                fieldRow("Cc", text: $composer.ccText, field: .cc) { EmptyView() }
            }
            if composer.showBcc {
                fieldRow("Bcc", text: $composer.bccText, field: .bcc) { EmptyView() }
            }
            subjectRow
            TextEditor(text: $composer.draft.body)
                .font(.system(size: TypeScale.readingCSSSize))
                .foregroundStyle(Palette.ink)
                .scrollContentBackground(.hidden)
                .lineSpacing(3)
                .focused($field, equals: .body)
                .padding(.horizontal, Space.l - 5)
                .padding(.top, Space.m)
                .frame(maxHeight: .infinity)
                .accessibilityLabel("Message body")
            if !composer.draft.attachments.isEmpty {
                attachments
            }
            footer
        }
        .frame(width: 600, height: 500)
        .raisedSurface(radius: Radius.l)
        .overlay(alignment: .bottom) {
            if composer.snippetPicker != nil {
                SnippetPickerView(composer: composer)
                    .padding(.bottom, 60)
            }
        }
        .onChange(of: composer.draft.body) { old, new in
            composer.expandTrigger(old: old, new: new, snippets: model.snippets.snippets)
        }
        .onAppear { field = composer.draft.to.isEmpty ? .to : .body }
        .onChange(of: field) { old, _ in
            if old == .to || old == .cc || old == .bcc { composer.commitRecipients() }
            composer.autocomplete.clear()
        }
        .onChange(of: composer.toText) { _, _ in recipientsEdited(.to) }
        .onChange(of: composer.ccText) { _, _ in recipientsEdited(.cc) }
        .onChange(of: composer.bccText) { _, _ in recipientsEdited(.bcc) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(composer.title)
    }

    private var header: some View {
        HStack(spacing: Space.s) {
            Text(composer.title)
                .font(TypeScale.title)
                .foregroundStyle(Palette.ink)
            Spacer()
            SaveIndicator(state: composer.saveState, server: composer.serverState)
            IconButton(.close, label: "Close and keep draft", shortcut: ["esc"]) { model.closeComposer() }
        }
        .padding(.leading, Space.l)
        .padding(.trailing, Space.s)
        .frame(height: 44)
    }

    private func recipientsEdited(_ recipient: RecipientField) {
        composer.commitRecipients()
        if focusedRecipient == recipient { composer.recipientEdited(recipient) }
    }

    private var focusedRecipient: RecipientField? {
        switch field {
        case .to: .to
        case .cc: .cc
        case .bcc: .bcc
        default: nil
        }
    }

    private var fromRow: some View {
        HStack(spacing: Space.m) {
            label("From")
            Menu {
                ForEach(model.accounts) { account in
                    let identities = model.identities(for: account.id)
                    Section(identities.count > 1 ? account.displayName : "") {
                        ForEach(identities) { identity in
                            Button {
                                composer.setFrom(identity)
                            } label: {
                                Text(identity.displayName.isEmpty ? identity.address : "\(identity.displayName) — \(identity.address)")
                            }
                        }
                    }
                }
            } label: {
                if let account = model.account(composer.draft.fromAccountID) {
                    HStack(spacing: 6) {
                        Circle().fill(Palette.hue(account.hue)).frame(width: 6, height: 6)
                        Text(composer.draft.fromAddress ?? account.emailAddress).font(TypeScale.body).foregroundStyle(Palette.ink)
                        ProviderTag(account.provider.displayName)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(Palette.inkTertiary)
                    }
                }
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("Send from")
            Spacer()
        }
        .padding(.horizontal, Space.l)
        .frame(height: 36)
        .bottomRule()
    }

    private func fieldRow<Trailing: View>(_ title: String, text: Binding<String>, field f: Field, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: Space.m) {
            label(title)
            TextField("", text: text, prompt: Text(f == .to ? "Name or address, separated by commas" : "").foregroundStyle(Palette.inkTertiary))
                .textFieldStyle(.plain)
                .font(TypeScale.body)
                .focused($field, equals: f)
                .accessibilityLabel(title)
            trailing()
        }
        .padding(.horizontal, Space.l)
        .frame(height: 36)
        .bottomRule()
        .overlay(alignment: .topLeading) {
            if composer.autocomplete.isVisible, composer.autocomplete.field.map(Self.field) == f {
                SuggestionList(autocomplete: composer.autocomplete) { composer.acceptSuggestion($0) }
                    .padding(.leading, Space.l + 50 + Space.m)
                    .offset(y: 34)
            }
        }
        .zIndex(composer.autocomplete.field.map(Self.field) == f ? 1 : 0)
    }

    private static func field(_ recipient: RecipientField) -> Field {
        switch recipient {
        case .to: .to
        case .cc: .cc
        case .bcc: .bcc
        }
    }

    private var subjectRow: some View {
        HStack(spacing: Space.m) {
            label("Subject")
            TextField("", text: $composer.draft.subject)
                .textFieldStyle(.plain)
                .font(TypeScale.bodyStrong)
                .focused($field, equals: .subject)
                .accessibilityLabel("Subject")
        }
        .padding(.horizontal, Space.l)
        .frame(height: 38)
        .bottomRule()
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(TypeScale.callout)
            .foregroundStyle(Palette.inkTertiary)
            .frame(width: 50, alignment: .leading)
            .accessibilityHidden(true)
    }

    private var attachments: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Space.s) {
                ForEach(composer.draft.attachments) { a in
                    HStack(spacing: 6) {
                        Icon(.attachment, size: 10).foregroundStyle(Palette.inkTertiary)
                        Text(a.filename).font(TypeScale.callout).foregroundStyle(Palette.ink).lineLimit(1)
                        Text(Formatting.bytes(a.byteCount)).font(TypeScale.mono).foregroundStyle(Palette.inkTertiary)
                        Button { composer.removeAttachment(a.id) } label: {
                            Icon(.close, size: 8, weight: .bold).foregroundStyle(Palette.inkTertiary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(a.filename)")
                    }
                    .padding(.horizontal, Space.s)
                    .frame(height: 26)
                    .background(Palette.sunken, in: .central(Radius.s))
                }
            }
            .padding(.horizontal, Space.l)
        }
        .scrollIndicators(.never)
        .padding(.vertical, Space.s)
    }

    private var footer: some View {
        HStack(spacing: Space.s) {
            Button { composer.commitRecipients(); model.send(composer) } label: {
                HStack(spacing: 6) {
                    Text("Send")
                    KeyCombo(["cmd", "return"], emphasized: true)
                }
            }
            .buttonStyle(.central(.primary))
            .keyboardShortcut(.return, modifiers: .command)
            Button { model.openSendLaterPicker(composer) } label: {
                HStack(spacing: 6) {
                    Text("Send later")
                    KeyCombo(["shift", "cmd", "return"])
                }
            }
            .buttonStyle(.central(.quiet))
            .help(AppModel.scheduledSendCaveat)
            IconButton(.drafts, label: "Insert snippet", shortcut: ["cmd", "j"]) { composer.openSnippetPicker(target: nil) }
            IconButton(.attachment, label: "Attach files", shortcut: ["shift", "cmd", "a"]) { composer.addAttachments() }
                .keyboardShortcut("a", modifiers: [.command, .shift])
            if let problem = composer.problem {
                Text(problem)
                    .font(TypeScale.caption)
                    .foregroundStyle(Palette.brick)
                    .transition(.opacity)
            } else if !model.isOnline {
                Text("You're offline. It will send when you reconnect.")
                    .font(TypeScale.caption)
                    .foregroundStyle(Palette.inkSecondary)
            }
            Spacer()
            IconButton(.trash, label: "Discard draft") { model.discardComposer() }
        }
        .padding(.horizontal, Space.m)
        .frame(height: 52)
        .topRule()
    }
}

private struct SaveIndicator: View {
    let state: ComposerModel.SaveState
    /// The server copy; shown once the local save is done.
    var server: DraftSyncState?

    var body: some View {
        HStack(spacing: 5) {
            switch state {
            case .unsaved:
                EmptyView()
            case .saving:
                PendingGlyph(size: 9)
                Text("Saving").font(TypeScale.mono).foregroundStyle(Palette.inkTertiary)
            case .saved(let date):
                switch server {
                case .failed:
                    Icon(.failed, size: 10).foregroundStyle(Palette.brick)
                    Text("Saved on this Mac — not synced").font(TypeScale.mono).foregroundStyle(Palette.brick)
                case .savedLocally, .syncing:
                    PendingGlyph(size: 9)
                    Text("Saved on this Mac \(Formatting.clock(date))").font(TypeScale.mono).foregroundStyle(Palette.inkTertiary)
                case .synced, nil:
                    Icon(.check, size: 9, weight: .bold).foregroundStyle(Palette.sage)
                    Text("Draft saved \(Formatting.clock(date))").font(TypeScale.mono).foregroundStyle(Palette.inkTertiary)
                }
            case .failed:
                Icon(.failed, size: 10).foregroundStyle(Palette.brick)
                Text("Not saved — still on this Mac").font(TypeScale.mono).foregroundStyle(Palette.brick)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Recipient suggestions under the field being typed in. ↑/↓ move, Return or Tab picks,
/// Esc dismisses (handled by `KeyRouter`, which sees keys before the text field).
private struct SuggestionList: View {
    let autocomplete: RecipientAutocomplete
    let pick: (Person) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(autocomplete.suggestions.enumerated()), id: \.element.email) { index, person in
                Button { pick(person) } label: {
                    HStack(spacing: Space.s) {
                        Text(person.name.isEmpty ? person.email : person.name)
                            .font(TypeScale.body).foregroundStyle(Palette.ink).lineLimit(1)
                        if !person.name.isEmpty {
                            Text(person.email).font(TypeScale.callout).foregroundStyle(Palette.inkTertiary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, Space.s)
                    .frame(height: 26)
                    .background(index == autocomplete.index ? Palette.hover : .clear, in: .central(Radius.s))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(person.name.isEmpty ? person.email : "\(person.name), \(person.email)")
                .accessibilityAddTraits(index == autocomplete.index ? .isSelected : [])
            }
        }
        .padding(Space.xs)
        .frame(width: 380, alignment: .leading)
        .raisedSurface(radius: Radius.m)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Suggestions")
    }
}
