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
    @State private var router: KeyRouter?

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
                            .padding(.leading, model.sidebarVisible && !model.focusMode ? 0 : Metrics.trafficLightsWidth)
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
            HintBar()
        }
        .background(Palette.canvas)
        .overlay(alignment: .bottom) {
            ToastStack()
                .padding(.bottom, Metrics.hintBarHeight + Space.m)
        }
        .overlay(alignment: .bottomTrailing) {
            if let composer = model.composer {
                ComposerView(composer: composer)
                    .id(composer.id)
                    .padding(.trailing, Space.xl)
                    .padding(.bottom, Metrics.hintBarHeight + Space.l)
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
        .onAppear {
            model.start()
            if router == nil {
                let r = KeyRouter(model: model)
                r.install()
                router = r
            }
        }
    }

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
