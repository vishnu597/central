import CentralDesign
import CentralMail
import SwiftUI

/// Search with structured filters. Typing `from:alex ` turns the filter into a
/// chip; free text stays editable. Results update as you type.
struct SearchField: View {
    @Environment(AppModel.self) private var model
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: 5) {
                Icon(.search, size: 11)
                    .foregroundStyle(focused ? Palette.ink : Palette.inkTertiary)
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(model.searchTokens) { token in
                            TokenChip(key: token.key.rawValue, value: token.value) { model.removeSearchToken(token) }
                        }
                        TextField("", text: $model.searchInput, prompt: Text(prompt).foregroundStyle(Palette.inkTertiary))
                            .textFieldStyle(.plain)
                            .font(TypeScale.body)
                            .foregroundStyle(Palette.ink)
                            .focused($focused)
                            .frame(minWidth: 120)
                            .onChange(of: model.searchInput) { _, _ in model.searchInputChanged() }
                            .accessibilityLabel("Search mail")
                            .accessibilityHint("Use filters like from:, to:, has:attachment, before:")
                    }
                }
                .scrollIndicators(.never)
                if model.isSearching {
                    Button { model.clearSearch() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.inkTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                } else if !focused {
                    Keycap("/")
                }
            }
            .padding(.horizontal, Space.s)
            .frame(height: 30)
            .background(Palette.sunken.opacity(focused ? 1 : 0.7), in: .central(Radius.m))
            .overlay {
                RoundedRectangle.central(Radius.m)
                    .strokeBorder(focused ? Palette.marigold.opacity(0.9) : Palette.rule, lineWidth: focused ? 1.5 : 0.5)
            }
            .contentShape(.rect)
            .onTapGesture { focused = true }

            if focused && model.searchInput.isEmpty && model.searchTokens.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(SearchToken.suggestions, id: \.self) { s in
                            SuggestionChip(s) { model.addSearchToken(s) }
                        }
                    }
                }
                .scrollIndicators(.never)
                .transition(.opacity)
            }
        }
        .motion(.quick, value: focused)
        .onChange(of: model.searchFocused) { _, new in if focused != new { focused = new } }
        .onChange(of: focused) { _, new in
            if model.searchFocused != new { model.searchFocused = new }
            if new { model.focus(.list) }
        }
    }

    private var prompt: String {
        model.searchTokens.isEmpty ? "Search all mail" : "Add words"
    }
}
