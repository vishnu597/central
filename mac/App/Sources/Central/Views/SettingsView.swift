import AppKit
import CentralDesign
import CentralMail
import SwiftUI

/// The Settings window (⌘,).
struct SettingsView: View {
    var body: some View {
        TabView {
            AccountsSettings()
                .tabItem { Label("Accounts", systemImage: "person.crop.circle") }
            ShortcutsSettingsView()
                .tabItem { Label("Shortcuts", systemImage: "keyboard") }
            SnippetSettingsView()
                .tabItem { Label("Snippets", systemImage: "text.quote") }
        }
        .frame(width: 700, height: 580)
    }
}

/// Every command with its key and menu shortcut. Click a shortcut to record a
/// new one; conflicts offer to swap or replace.
struct ShortcutsSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var recorder = ShortcutRecorder()
    @State private var pending: PendingChange?
    @State private var problem: (ref: KeyBindingRef, message: String)?
    @State private var confirmResetAll = false
    @AppStorage(HintBar.alwaysShowKey) private var alwaysShowHints = false

    struct PendingChange {
        let ref: KeyBindingRef
        let binding: KeyBinding
        let conflicts: [KeyBindingConflict]
    }

    private var store: KeyBindingStore { model.shortcuts }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.m) {
                TextField("Search commands or keys", text: $query)
                    .textFieldStyle(.roundedBorder)
                Button("Reset All…") { confirmResetAll = true }
                    .disabled(!store.resolver.hasOverrides)
            }
            .padding(Space.l)
            HStack {
                Text("Command")
                Spacer()
                Text("Shortcut").frame(width: 150, alignment: .leading)
                Text("Menu bar").frame(width: 150, alignment: .leading)
                Color.clear.frame(width: 22, height: 1)
            }
            .font(TypeScale.captionStrong)
            .foregroundStyle(.secondary)
            .padding(.horizontal, Space.l + Space.m)
            .padding(.bottom, Space.xs)
            List {
                ForEach(groups, id: \.0) { group, commands in
                    Section(group.rawValue) {
                        ForEach(commands) { row($0) }
                    }
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            VStack(alignment: .leading, spacing: Space.s) {
                Toggle("Always show shortcut hints at the bottom of the window", isOn: $alwaysShowHints)
                Text("Shortcut keys work when you're not typing. Sequences are two plain keys, like G then I. Menu bar shortcuts need ⌘ or ⌃. While recording, Esc cancels and Delete clears.")
                    .font(TypeScale.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Space.l)
        }
        .confirmationDialog("Reset all shortcuts to their defaults?", isPresented: $confirmResetAll) {
            Button("Reset All", role: .destructive) {
                pending = nil
                store.resetAll()
            }
        }
        .onDisappear { recorder.cancel() }
        .onAppear {
            recorder.store = store
            recorder.onFinish = { ref, binding in apply(binding, to: ref) }
        }
    }

    private var groups: [(Command.Group, [Command])] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return Command.Group.allCases.compactMap { group in
            if group == .developer && model.mock == nil { return nil }
            let commands = Command.allCases.filter { c in
                guard c.group == group else { return false }
                guard !q.isEmpty else { return true }
                if c.title.lowercased().contains(q) { return true }
                return KeyBindingSlot.allCases.contains { slot in
                    guard let b = store.binding(c, slot) else { return false }
                    return b.description.lowercased().contains(q) || b.serialized.contains(q)
                }
            }
            return commands.isEmpty ? nil : (group, commands)
        }
    }

    @ViewBuilder
    private func row(_ command: Command) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.m) {
                Text(command.title)
                Spacer(minLength: Space.m)
                cell(KeyBindingRef(command.bindingID, .key))
                cell(KeyBindingRef(command.bindingID, .menu))
                Button {
                    pending = nil
                    store.reset(command: command.bindingID)
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .buttonStyle(.borderless)
                .help("Reset to default")
                .frame(width: 22)
                .opacity(store.resolver.isOverridden(command.bindingID) ? 1 : 0)
                .disabled(!store.resolver.isOverridden(command.bindingID))
            }
            if let pending, pending.ref.commandID == command.bindingID {
                conflictBanner(pending)
            }
            if let problem, problem.ref.commandID == command.bindingID {
                Text(problem.message).font(TypeScale.caption).foregroundStyle(.red)
            }
        }
        .padding(.vertical, 2)
    }

    private func cell(_ ref: KeyBindingRef) -> some View {
        let recording = recorder.target == ref
        let binding = store.resolver.binding(ref)
        return Button {
            problem = nil
            pending = nil
            recorder.start(ref)
        } label: {
            HStack {
                if recording {
                    Text(recorder.partial.map { "\($0.description) then…" } ?? "Type shortcut…")
                        .foregroundStyle(Color.accentColor)
                } else if let binding {
                    KeyCombo(binding.tokens, style: binding.comboStyle)
                } else {
                    Text("None").foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(width: 150, height: 24)
            .background(RoundedRectangle(cornerRadius: 5).fill(recording ? Color.accentColor.opacity(0.12) : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(recording ? Color.accentColor : Color.secondary.opacity(0.25)))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(ref.slot == .key ? "Shortcut" : "Menu bar shortcut"): \(binding?.description ?? "none")")
        .accessibilityHint("Click, then type a new shortcut")
        .contextMenu {
            Button("Clear") { apply(nil, to: ref) }.disabled(binding == nil)
            Button("Reset to Default\(store.resolver.defaultBinding(ref).map { " (\($0.description))" } ?? "")") {
                pending = nil
                store.reset(ref)
            }
            .disabled(!store.resolver.isOverridden(ref))
        }
    }

    private func conflictBanner(_ change: PendingChange) -> some View {
        let names = change.conflicts.map { c -> String in
            let title = Command(rawValue: c.ref.commandID)?.title ?? c.ref.commandID
            return "“\(title)” (\(c.binding.description))"
        }
        let canSwap = store.canSwap(change.binding, into: change.ref)
        return HStack(spacing: Space.s) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(change.conflicts.contains { $0.kind == .prefix }
                 ? "\(change.binding.description) overlaps \(names.joined(separator: ", ")): one starts the other's sequence."
                 : "\(change.binding.description) is used by \(names.joined(separator: ", ")).")
                .font(TypeScale.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Space.s)
            Button("Swap") { resolve(change, .swap) }
                .disabled(!canSwap)
                .help(canSwap ? "Give the other command this one's current shortcut" : "Swapping isn't possible here")
            Button("Replace") { resolve(change, .replace) }
                .help("Remove the shortcut from the other command")
            Button("Cancel") { pending = nil }
                .keyboardShortcut(.cancelAction)
        }
        .controlSize(.small)
        .padding(Space.s)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.1)))
    }

    private func apply(_ binding: KeyBinding?, to ref: KeyBindingRef) {
        problem = nil
        pending = nil
        switch store.check(binding, for: ref) {
        case .unchanged: break
        case .ok: try? store.assign(binding, to: ref)
        case .problem(let p): problem = (ref, p.message)
        case .conflicts(let c):
            if let binding { pending = PendingChange(ref: ref, binding: binding, conflicts: c) }
        }
    }

    private func resolve(_ change: PendingChange, _ resolution: KeyBindingResolution) {
        do {
            try store.assign(change.binding, to: change.ref, resolving: resolution)
            pending = nil
        } catch {
            pending = nil
            problem = (change.ref, "Couldn't swap those shortcuts. Try Replace instead.")
        }
    }
}

/// Captures key presses for the shortcut being recorded. While it's active,
/// every key-down goes to it (nothing reaches menus or the mailbox window).
@MainActor
@Observable
final class ShortcutRecorder {
    private(set) var target: KeyBindingRef?
    /// The first key of a possible sequence, waiting for a second.
    private(set) var partial: KeyStroke?

    @ObservationIgnored weak var store: KeyBindingStore?
    @ObservationIgnored var onFinish: ((KeyBindingRef, KeyBinding?) -> Void)?
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var timer: Task<Void, Never>?

    /// How long to wait for the second key of a sequence.
    static let sequenceWindow: Duration = .milliseconds(900)

    func start(_ ref: KeyBindingRef) {
        cancel()
        target = ref
        store?.isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            nonisolated(unsafe) let e = event
            MainActor.assumeIsolated { self?.handle(e) }
            return nil
        }
    }

    func cancel() {
        timer?.cancel()
        timer = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        target = nil
        partial = nil
        store?.isRecording = false
    }

    private func handle(_ event: NSEvent) {
        guard let ref = target, let stroke = KeyStroke(event: event) else { return }
        let plain = stroke.modifiers.isEmpty
        if plain && stroke.key == "esc" { cancel(); return }
        if plain && stroke.key == "delete" && partial == nil { finish(ref, nil); return }
        if let first = partial {
            finish(ref, KeyBinding([first, stroke]))
            return
        }
        if ref.slot == .menu || stroke.isChord {
            finish(ref, KeyBinding(stroke))
            return
        }
        // A plain key might start a sequence: wait briefly for a second one.
        partial = stroke
        timer = Task { [weak self] in
            try? await Task.sleep(for: Self.sequenceWindow)
            guard !Task.isCancelled, let self, let first = self.partial else { return }
            self.finish(ref, KeyBinding(first))
        }
    }

    private func finish(_ ref: KeyBindingRef, _ binding: KeyBinding?) {
        let done = onFinish
        cancel()
        done?(ref, binding)
    }
}

/// Connected accounts: status, reconnect, remove, and the signature for each send-as address.
private struct AccountsSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if model.accounts.isEmpty {
            VStack(spacing: Space.s) {
                Text("No accounts connected").font(TypeScale.bodyStrong).foregroundStyle(Palette.ink)
                Text("Add Gmail or Outlook from the main window.").font(TypeScale.callout).foregroundStyle(Palette.inkSecondary)
                addButton
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.l) {
                    ForEach(model.accounts) { account in
                        AccountSettingsCard(account: account)
                    }
                    addButton
                }
                .padding(Space.l)
            }
        }
    }
}

extension AccountsSettings {
    /// Opens the connect screen in the main window, where the browser sign-in is anchored.
    private var addButton: some View {
        Button("Add Account…") {
            model.showAddAccount()
            openWindow(id: "main")
        }
    }
}

private struct AccountSettingsCard: View {
    @Environment(AppModel.self) private var model
    let account: Account
    @State private var confirmingRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: Space.s) {
                        Text(account.displayName.isEmpty ? account.emailAddress : account.displayName)
                            .font(TypeScale.bodyStrong).foregroundStyle(Palette.ink)
                        ProviderTag(account.provider.displayName)
                    }
                    Text(account.emailAddress).font(TypeScale.callout).foregroundStyle(Palette.inkSecondary)
                }
                Spacer()
                if model.connector != nil {
                    Button(model.reconnecting.contains(account.id) ? "Reconnecting…" : "Reconnect") { model.reconnect(account.id) }
                        .buttonStyle(.central(model.needsReconnect.contains(account.id) ? .primary : .secondary, size: .small))
                        .disabled(model.reconnecting.contains(account.id))
                }
                Button("Remove…", role: .destructive) { confirmingRemoval = true }
                    .buttonStyle(.central(.secondary, size: .small))
            }
            if model.needsReconnect.contains(account.id) {
                Text("Signed out. Changes you make are saved and sync after you reconnect.")
                    .font(TypeScale.caption).foregroundStyle(Palette.brick)
            }
            ForEach(model.identities(for: account.id)) { identity in
                SignatureEditor(identity: identity, showsAddress: model.identities(for: account.id).count > 1)
            }
        }
        .padding(Space.m)
        .background(Palette.sunken.opacity(0.5), in: .central(Radius.m))
        .accountRemovalConfirmation(account, isPresented: $confirmingRemoval)
    }
}

/// Edits one address's signature. Saves shortly after typing stops; "Use Gmail's" drops the
/// local edit and goes back to the provider's signature.
private struct SignatureEditor: View {
    @Environment(AppModel.self) private var model
    let identity: SendIdentity
    let showsAddress: Bool
    @State private var text = ""
    @State private var save: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack {
                Text(showsAddress ? "Signature for \(identity.address)" : "Signature")
                    .font(TypeScale.callout).foregroundStyle(Palette.inkSecondary)
                Spacer()
                if identity.customSignature != nil, identity.providerSignature != nil {
                    Button("Use Gmail's") {
                        save?.cancel()
                        model.setSignature(nil, for: identity)
                        text = identity.providerSignature ?? ""
                    }
                    .buttonStyle(.central(.quiet, size: .small))
                }
            }
            TextEditor(text: $text)
                .font(Typeface.sans.font(12))
                .scrollContentBackground(.hidden)
                .frame(height: 64)
                .padding(Space.xs)
                .background(Palette.canvas, in: .central(Radius.s))
                .overlay { RoundedRectangle.central(Radius.s).strokeBorder(Palette.rule, lineWidth: 0.5) }
                .accessibilityLabel("Signature for \(identity.address)")
        }
        .onAppear { text = identity.signature }
        .onChange(of: text) { _, new in
            guard new != identity.signature else { return }
            save?.cancel()
            save = Task {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                model.setSignature(new, for: identity)
            }
        }
    }
}
