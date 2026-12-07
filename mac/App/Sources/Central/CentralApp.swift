import AppKit
import CentralDesign
import CentralMail
import CentralMailLive
import SwiftUI

@main
struct CentralApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model: AppModel
    @AppStorage("CentralAppearance") private var appearance = "system"
    @AppStorage(HintBar.alwaysShowKey) private var alwaysShowHints = false

    init() {
        let defaults = UserDefaults.standard
        // Demo scenes and window snapshots are authored against the mock corpus.
        let useMock = defaults.bool(forKey: "CentralMockData")
            || defaults.string(forKey: "CentralScene") != nil || defaults.string(forKey: "CentralSnapshot") != nil
        if useMock {
            // The mock builds its corpus lazily on its own actor, so this is free.
            let conversationCount = defaults.integer(forKey: "CentralMockConversations")
            let mock = MockMailboxDataSource(conversationCount: conversationCount > 0 ? conversationCount : 6_000)
            _model = State(initialValue: AppModel(data: mock, mock: mock))
        } else {
            // Store, sync engine and providers open on a background task; the UI starts at once.
            // A scripted benchmark launch never configures OAuth, so it can't reach a provider.
            let live = BenchmarkLaunch.isEnabled
                ? LiveLaunch.make(auth: AuthConfiguration(google: nil, microsoft: nil))
                : LiveLaunch.make()
            _model = State(initialValue: AppModel(data: live.data, connector: live.connector))
        }
    }

    var body: some Scene {
        Window("Central", id: "main") {
            RootView()
                .environment(model)
                .font(TypeScale.body)
                .frame(minWidth: 1000, minHeight: 620)
                .onAppear { applyAppearance(appearance) }
                .onChange(of: appearance) { _, new in applyAppearance(new) }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1380, height: 860)
        .commands { CentralCommands(model: model, appearance: $appearance, alwaysShowHints: $alwaysShowHints) }

        Settings {
            SettingsView()
                .environment(model)
                .font(TypeScale.body)
        }
    }

    private func applyAppearance(_ value: String) {
        NSApp.appearance = switch value {
        case "light": NSAppearance(named: .aqua)
        case "dark": NSAppearance(named: .darkAqua)
        default: nil
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare SwiftPM executable; harmless in the bundle.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// The menu bar mirrors the command table, so every action is reachable (and
/// its shortcut learnable) without the keyboard router or the palette.
struct CentralCommands: Commands {
    let model: AppModel
    @Binding var appearance: String
    @Binding var alwaysShowHints: Bool

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            item(.compose)
        }
        // ⌘Z: the text field's own undo while editing, the app's Undo (same as `z`) otherwise.
        CommandGroup(replacing: .undoRedo) {
            Button("Undo") {
                switch KeyRoutePolicy.undoRoute(textFocused: KeyRouter.textHasFocus(in: NSApp.keyWindow)) {
                case .textField: NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
                case .app: model.performUndo()
                }
            }
            .keyboardShortcut("z")
            Button("Redo") { NSApp.sendAction(Selector(("redo:")), to: nil, from: nil) }
                .keyboardShortcut("z", modifiers: [.command, .shift])
        }
        CommandGroup(after: .newItem) {
            Divider()
            item(.reply)
            item(.replyAll)
            item(.forward)
            Divider()
            item(.sendLater)
            item(.insertSnippet)
            item(.manageSnippets)
            Divider()
            item(.addAccount)
        }
        CommandMenu("Message") {
            item(.archive)
            item(.trash)
            item(.markSpam)
            Divider()
            item(.snooze)
            item(.unsnooze)
            Divider()
            item(.toggleStar)
            item(.toggleUnread)
            Divider()
            item(.toggleSelect)
            item(.selectAll)
            item(.clearSelection)
            Divider()
            item(.undo)
        }
        CommandMenu("Go") {
            item(.goInbox)
            item(.goStarred)
            item(.goSent)
            item(.goDrafts)
            item(.goArchive)
            item(.goSnoozed)
            item(.goScheduled)
            Divider()
            item(.next)
            item(.previous)
            Divider()
            item(.search)
            item(.palette)
        }
        CommandGroup(before: .sidebar) {
            item(.toggleSidebar)
            item(.toggleFocusMode)
            item(.loadImages)
            Toggle("Always Show Shortcut Hints", isOn: $alwaysShowHints)
            Divider()
            Picker("Appearance", selection: $appearance) {
                Text("System").tag("system")
                Text("Light").tag("light")
                Text("Dark").tag("dark")
            }
            Divider()
        }
        CommandGroup(replacing: .help) {
            item(.showShortcuts)
        }
        CommandMenu("Developer") {
            item(.devToggleOffline)
            item(.devFailNextAction)
            item(.devFailNextSend)
            item(.devDeliverMail)
            Divider()
            item(.devShowOnboarding)
        }
    }

    @ViewBuilder
    private func item(_ command: Command) -> some View {
        let title = command.title(in: model) + command.menuSuffix(model.shortcuts)
        if let shortcut = model.shortcuts.menuShortcut(command) {
            Button(title) { model.perform(command) }
                .keyboardShortcut(shortcut)
                .disabled(!model.canPerform(command))
        } else {
            Button(title) { model.perform(command) }
                .disabled(!model.canPerform(command))
        }
    }
}

extension Command {
    /// Single-key shortcuts can't be menu key equivalents (they'd fire while
    /// typing), so menus teach them in the title instead.
    @MainActor func menuSuffix(_ shortcuts: KeyBindingStore) -> String {
        guard shortcuts.menuShortcut(self) == nil, let key = shortcuts.binding(self, .key) else { return "" }
        let shown = key.strokes.map { $0.tokens.map(Keycap.display).joined() }.joined(separator: " then ")
        return "   (\(shown))"
    }
}
