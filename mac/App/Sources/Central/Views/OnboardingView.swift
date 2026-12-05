import CentralDesign
import CentralMail
import SwiftUI

/// First run. Gets you to a working inbox in one or two clicks; history keeps
/// syncing afterwards and never holds the window hostage.
struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @State private var connecting: ProviderKind?
    @State private var connected: [ProviderKind] = []
    @State private var problem: String?

    var body: some View {
        ZStack {
            Palette.canvas
            VStack(alignment: .leading, spacing: Space.xxl) {
                VStack(alignment: .leading, spacing: Space.m) {
                    HStack(alignment: .center, spacing: Space.m) {
                        Capsule().fill(Palette.marigold).frame(width: 4, height: 34)
                        Text("Central")
                            .font(TypeScale.wordmark)
                            .foregroundStyle(Palette.ink)
                    }
                    Text("Gmail and Outlook in one window, built to move at the speed you read.")
                        .font(.system(size: 15))
                        .foregroundStyle(Palette.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(spacing: Space.s) {
                    connectRow(.gmail)
                    connectRow(.outlook)
                    if let problem {
                        Text(problem)
                            .font(TypeScale.caption)
                            .foregroundStyle(Palette.inkSecondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(Space.m)
                            .background(Palette.sunken, in: .central(Radius.m))
                            .accessibilityLabel("Sign-in problem: \(problem)")
                    }
                }

                VStack(alignment: .leading, spacing: Space.m) {
                    Button { model.finishOnboarding() } label: {
                        HStack(spacing: Space.s) {
                            Text("Open Inbox")
                            KeyCombo(["return"], emphasized: true)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.central(.primary, size: .large))
                    .keyboardShortcut(.return, modifiers: [])
                    .disabled(connected.isEmpty && model.accounts.isEmpty)
                    Text(connected.isEmpty
                         ? "You sign in with your browser, so Central never sees your password. Add more accounts later with File → Add account…"
                         : "Your recent mail is ready. Older mail keeps syncing in the background, and search picks it up as it lands.")
                        .font(TypeScale.caption)
                        .foregroundStyle(Palette.inkTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(width: 420)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    private func connectRow(_ provider: ProviderKind) -> some View {
        let accounts = model.accounts.filter { $0.provider == provider }
        let isConnected = connected.contains(provider) || (model.connector != nil && !accounts.isEmpty)
        return HStack(spacing: Space.m) {
            Text(provider == .gmail ? "G" : "O")
                .font(.system(size: 13, weight: .semibold, design: .serif))
                .foregroundStyle(Palette.inkSecondary)
                .frame(width: 32, height: 32)
                .background(Palette.sunken, in: .central(Radius.m))
            VStack(alignment: .leading, spacing: 2) {
                Text(provider == .gmail ? "Google account" : "Microsoft account")
                    .font(TypeScale.bodyStrong)
                    .foregroundStyle(Palette.ink)
                Text(isConnected ? accounts.map(\.emailAddress).joined(separator: ", ")
                     : provider == .gmail ? "Gmail and Google Workspace" : "Outlook.com and Microsoft 365")
                    .font(TypeScale.caption)
                    .foregroundStyle(Palette.inkTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: Space.s)
            if isConnected {
                HStack(spacing: 4) {
                    Icon(.check, size: 10, weight: .bold).foregroundStyle(Palette.sage)
                    Text("Connected").font(TypeScale.captionStrong).foregroundStyle(Palette.sage)
                }
            } else if connecting == provider {
                HStack(spacing: 6) {
                    PendingGlyph(size: 10)
                    Text("Connecting").font(TypeScale.caption).foregroundStyle(Palette.inkSecondary)
                }
            } else {
                Button("Connect") { connect(provider) }
                    .buttonStyle(.central(.secondary, size: .small))
            }
        }
        .padding(Space.m)
        .background(Palette.surface, in: .central(Radius.l))
        .overlay { RoundedRectangle.central(Radius.l).strokeBorder(Palette.rule, lineWidth: 1) }
        .accessibilityElement(children: .combine)
    }

    private func connect(_ provider: ProviderKind) {
        problem = nil
        guard let connector = model.connector else {
            // Mock data: simulated sign-in.
            connecting = provider
            Task {
                try? await Task.sleep(for: .milliseconds(900))
                withMotion(.quick) {
                    connected.append(provider)
                    connecting = nil
                }
            }
            return
        }
        guard connector.isConfigured(provider) else {
            problem = connector.configurationHelp(provider)
            return
        }
        connecting = provider
        Task {
            do {
                let account = try await connector.connect(provider)
                await model.accountConnected(account)
                withMotion(.quick) {
                    if !connected.contains(provider) { connected.append(provider) }
                    connecting = nil
                }
            } catch {
                connecting = nil
                problem = (error as? LocalizedError)?.errorDescription ?? "Couldn't connect: \(error)"
            }
        }
    }
}
