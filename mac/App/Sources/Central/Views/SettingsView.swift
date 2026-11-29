import CentralDesign
import CentralMail
import SwiftUI

/// Central > Settings (⌘,).
struct SettingsView: View {
    var body: some View {
        TabView {
            AccountsSettings()
                .tabItem { Label("Accounts", systemImage: "person.crop.circle") }
        }
        .frame(width: 620, height: 520)
    }
}

/// Connected accounts: status, reconnect, remove, and the signature for each send-as address.
private struct AccountsSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.accounts.isEmpty {
            VStack(spacing: Space.s) {
                Text("No accounts connected").font(TypeScale.bodyStrong).foregroundStyle(Palette.ink)
                Text("Add Gmail or Outlook from the main window.").font(TypeScale.callout).foregroundStyle(Palette.inkSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.l) {
                    ForEach(model.accounts) { account in
                        AccountSettingsCard(account: account)
                    }
                }
                .padding(Space.l)
            }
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
                Circle().fill(Palette.hue(account.hue)).frame(width: 8, height: 8)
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
                .font(.system(size: 12))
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
