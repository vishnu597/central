import CentralDesign
import CentralMail
import SwiftUI

/// First run. Gets you to a working inbox in one or two clicks; history keeps
/// syncing afterwards and never holds the window hostage.
struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @State private var connecting: ProviderKind?
    @State private var connected: [ProviderKind] = []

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
                    .disabled(connected.isEmpty)
                    Text(connected.isEmpty
                         ? "You sign in with your browser, so Central never sees your password. Add more accounts later from the sidebar."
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
        let isConnected = connected.contains(provider)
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
        connecting = provider
        Task {
            // Mock sign-in; the real flow is OAuth with PKCE in the system browser.
            try? await Task.sleep(for: .milliseconds(900))
            withMotion(.quick) {
                connected.append(provider)
                connecting = nil
            }
        }
    }
}
