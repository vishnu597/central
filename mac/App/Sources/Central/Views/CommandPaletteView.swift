import CentralDesign
import CentralMail
import SwiftUI

struct CommandPaletteView: View {
    @Environment(AppModel.self) private var model
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var model = model
        let entries = model.paletteEntries
        ZStack(alignment: .top) {
            Palette.scrim
                .contentShape(.rect)
                .onTapGesture { model.paletteVisible = false }
                .accessibilityHidden(true)
            VStack(spacing: 0) {
                HStack(spacing: Space.m) {
                    Icon(.command, size: 13).foregroundStyle(Palette.marigoldInk)
                    TextField("", text: $model.paletteQuery, prompt: Text("Type a command or a mailbox").foregroundStyle(Palette.inkTertiary))
                        .textFieldStyle(.plain)
                        .font(.system(size: 16))
                        .foregroundStyle(Palette.ink)
                        .focused($focused)
                        .accessibilityLabel("Command")
                    Keycap("esc")
                }
                .padding(.horizontal, Space.l)
                .frame(height: 52)
                Rectangle().fill(Palette.rule).frame(height: 1)
                if entries.isEmpty {
                    Text("No command or mailbox matches “\(model.paletteQuery)”.")
                        .font(TypeScale.callout)
                        .foregroundStyle(Palette.inkSecondary)
                        .padding(Space.xl)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 1) {
                                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                                    PaletteRow(entry: entry, isCursor: index == model.paletteIndex)
                                        .id(index)
                                        .onTapGesture { model.paletteRun(entry) }
                                        .onHover { if $0 { model.paletteIndex = index } }
                                }
                            }
                            .padding(Space.s)
                        }
                        .frame(maxHeight: 380)
                        .onChange(of: model.paletteIndex) { _, i in proxy.scrollTo(i) }
                    }
                }
                HStack(spacing: Space.l) {
                    ShortcutHint("Move", keys: ["up", "down"])
                    ShortcutHint("Run", keys: ["return"])
                    ShortcutHint("Close", keys: ["esc"])
                    Spacer()
                    Text("Every action here is also in the menu bar")
                        .font(TypeScale.caption)
                        .foregroundStyle(Palette.inkTertiary)
                }
                .padding(.horizontal, Space.l)
                .frame(height: 34)
                .background(Palette.sunken.opacity(0.5))
                .topRule()
            }
            .frame(width: 600)
            .fixedSize(horizontal: false, vertical: true)
            .clipShape(.central(Radius.xl))
            .raisedSurface(radius: Radius.xl)
            .padding(.top, 110)
        }
        .onAppear { focused = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Command palette")
        .accessibilityAddTraits(.isModal)
    }
}

private struct PaletteRow: View {
    let entry: PaletteEntry
    let isCursor: Bool

    var body: some View {
        HStack(spacing: Space.m) {
            Icon(entry.icon, size: 12)
                .foregroundStyle(isCursor ? Palette.marigoldInk : Palette.inkSecondary)
            Text(entry.title)
                .font(isCursor ? TypeScale.bodyMedium : TypeScale.body)
                .foregroundStyle(Palette.ink)
                .lineLimit(1)
            if let subtitle = entry.subtitle {
                Text(subtitle)
                    .font(TypeScale.caption)
                    .foregroundStyle(Palette.inkTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: Space.s)
            if !entry.keys.isEmpty {
                KeyCombo(entry.keys, style: entry.keyStyle)
            }
        }
        .padding(.leading, Space.m)
        .padding(.trailing, Space.s)
        .frame(height: 34)
        .background(CursorRowBackground(RowState(isCursor: isCursor)))
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCursor ? [.isSelected, .isButton] : .isButton)
    }
}
