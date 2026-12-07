import CentralDesign
import CentralMail
import SwiftUI

/// The window: sidebar | conversation list | reader, a contextual hint bar,
/// and the floating layers (toasts, composer, palette) above them.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("CentralSidebarWidth") private var sidebarWidth: Double = 236
    @AppStorage("CentralListWidth") private var listWidth: Double = 404
    @AppStorage(HintBar.alwaysShowKey) private var alwaysShowHints = false
    @State private var router: KeyRouter?
    @State private var hostWindow = WindowBox()
    /// Vertical centre of the traffic lights, from the window itself, so the
    /// sidebar toggle sits on their line whatever the macOS version draws.
    @State private var trafficLightsMidY: CGFloat = 14

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if model.sidebarVisible && !model.focusMode {
                    SidebarView()
                        .frame(width: sidebarWidth)
                        .transition(.central(edge: .leading, reduceMotion: reduceMotion))
                    PaneDivider(width: widthBinding($sidebarWidth), range: Metrics.sidebarWidth, defaultWidth: 236)
                }
                VStack(spacing: 0) {
                    if !model.isOnline {
                        Banner(icon: .offline, title: "You're offline.",
                               message: offlineMessage,
                               actionTitle: model.mock != nil ? "Go online" : nil,
                               action: model.mock != nil ? { model.perform(.devToggleOffline) } : nil)
                            .padding(.leading, model.sidebarVisible && !model.focusMode ? 0 : Metrics.windowControlsWidth)
                            .transition(.opacity)
                    }
                    HStack(spacing: 0) {
                        if !model.focusMode && model.isScheduledScope {
                            ScheduledListView()
                                .frame(width: listWidth)
                            PaneDivider(width: widthBinding($listWidth), range: Metrics.listWidth, defaultWidth: 404)
                        } else if !model.focusMode {
                            ConversationListView()
                                .frame(width: listWidth)
                                .transition(.central(edge: .leading, reduceMotion: reduceMotion))
                            PaneDivider(width: widthBinding($listWidth), range: Metrics.listWidth, defaultWidth: 404)
                        }
                        Group {
                            if model.isScheduledScope { ScheduledDetailView() } else { ReaderView() }
                        }
                            .frame(minWidth: Metrics.readerMinWidth, maxWidth: .infinity)
                    }
                }
            }
            if alwaysShowHints { HintBar() }
        }
        .background(Palette.canvas)
        .overlay(alignment: .topLeading) {
            // One sidebar toggle, on the traffic lights' row so it never moves
            // whether the sidebar is open or closed.
            if !model.focusMode {
                IconButton(.sidebar, label: model.sidebarVisible ? "Hide sidebar" : "Show sidebar",
                           shortcut: model.shortcuts.tokens(.toggleSidebar)) { model.perform(.toggleSidebar) }
                    .padding(.leading, Metrics.trafficLightsWidth)
                    .padding(.top, max(0, trafficLightsMidY - Metrics.iconButtonSize / 2))
            }
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: Space.s) {
                ToastStack()
                if !alwaysShowHints && HintBar.hasTransientHints(model) {
                    HintBar(floating: true)
                }
            }
            .padding(.bottom, bottomInset + Space.m)
        }
        .overlay(alignment: .bottomTrailing) {
            if let composer = model.composer {
                ComposerView(composer: composer)
                    .id(composer.id)
                    .padding(.trailing, Space.xl)
                    .padding(.bottom, bottomInset + Space.l)
                    .transition(.centralScale(reduceMotion: reduceMotion))
            }
        }
        .overlay {
            if model.paletteVisible {
                CommandPaletteView()
                    .transition(.opacity)
            }
        }
        .overlay {
            if let picker = model.schedulePicker {
                SchedulePickerView(picker: picker)
                    .transition(.opacity)
            }
        }
        .overlay {
            if model.shortcutsVisible {
                ShortcutsOverlay()
                    .transition(.opacity)
            }
        }
        .overlay {
            if model.onboardingVisible {
                OnboardingView()
                    .transition(.opacity)
            }
        }
        .motion(.present, value: model.composer?.id)
        .motion(.quick, value: model.paletteVisible)
        .motion(.quick, value: model.shortcutsVisible)
        .ignoresSafeArea()
        .background(WindowReader { [hostWindow] window in
            hostWindow.window = window
            router?.window = window
            if let mid = Self.trafficLightsMidY(in: window), abs(mid - trafficLightsMidY) > 0.5 {
                trafficLightsMidY = mid
            }
        })
        .onAppear {
            model.start()
            if router == nil {
                let r = KeyRouter(model: model)
                r.window = hostWindow.window
                r.install()
                router = r
            }
        }
    }

    /// The close button's vertical centre, measured from the top of the window.
    private static func trafficLightsMidY(in window: NSWindow) -> CGFloat? {
        guard let button = window.standardWindowButton(.closeButton), let content = window.contentView else { return nil }
        let frame = button.convert(button.bounds, to: nil)
        let mid = content.bounds.height - content.convert(frame, from: nil).midY
        return mid > 0 && mid < 60 ? mid : nil
    }

    /// Room the permanent hint strip takes, when it's on.
    private var bottomInset: CGFloat { alwaysShowHints ? Metrics.hintBarHeight : 0 }

    private var offlineMessage: String {
        let waiting = model.waitingChanges
        return waiting == 0
            ? "Your mail is still here. Changes you make will sync when you reconnect."
            : "\(waiting) change\(waiting == 1 ? "" : "s") waiting. They'll sync when you reconnect."
    }

    private func widthBinding(_ storage: Binding<Double>) -> Binding<CGFloat> {
        Binding(get: { CGFloat(storage.wrappedValue) }, set: { storage.wrappedValue = Double($0) })
    }
}

/// Holds the main window without making it view state.
@MainActor
private final class WindowBox {
    weak var window: NSWindow?
}

/// Hands the hosting `NSWindow` to `found` once the view is in a window.
private struct WindowReader: NSViewRepresentable {
    let found: @MainActor (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView { Probe(found: found) }
    func updateNSView(_ view: NSView, context: Context) {
        if let window = view.window { found(window) }
    }

    private final class Probe: NSView {
        let found: @MainActor (NSWindow) -> Void
        init(found: @escaping @MainActor (NSWindow) -> Void) {
            self.found = found
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { found(window) }
        }
    }
}
