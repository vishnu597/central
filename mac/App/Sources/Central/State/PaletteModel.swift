import CentralDesign
import CentralMail
import Foundation

/// One row in the command palette.
struct PaletteEntry: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let icon: CentralIcon
    let keys: [String]
    let keyStyle: KeyCombo.Style
    let group: String
    let run: @MainActor () -> Void
}

extension AppModel {
    /// Everything the menus and toolbars can do, plus every mailbox, filtered
    /// by the palette query.
    var paletteEntries: [PaletteEntry] {
        var entries: [PaletteEntry] = []
        for command in Command.paletteCommands where canPerform(command) {
            if command.group == .developer && mock == nil { continue }
            entries.append(PaletteEntry(
                id: "cmd-" + command.rawValue, title: command.title(in: self), subtitle: nil, icon: command.icon,
                keys: shortcuts.tokens(command), keyStyle: shortcuts.style(command), group: command.group.rawValue,
                run: { [weak self] in self?.perform(command) }))
        }
        if canPerform(.snooze) {
            for (preset, date) in SchedulePreset.available(SchedulePreset.snoozeChoices) {
                entries.append(PaletteEntry(
                    id: "snooze-" + preset.rawValue, title: "Snooze until \(preset.title().lowercased())", subtitle: Formatting.later(date),
                    icon: .snoozed, keys: [], keyStyle: .chord, group: Command.Group.triage.rawValue,
                    run: { [weak self] in
                        guard let self else { return }
                        self.perform(.snooze(until: date), on: self.targets.map(\.id), label: "Snoozed until \(Formatting.later(date))")
                    }))
            }
        }
        for mb in mailboxes {
            let accountName = account(mb.accountID)?.displayName ?? ""
            entries.append(PaletteEntry(
                id: "go-\(mb.accountID.rawValue)-\(mb.id)", title: "Go to \(mb.name)", subtitle: accountName,
                icon: Self.icon(for: mb.role), keys: [], keyStyle: .chord, group: "Mailboxes",
                run: { [weak self] in self?.go(to: .mailbox(mb.accountID, mb.id)); self?.focus(.list) }))
        }
        let query = paletteQuery.trimmed.lowercased()
        guard !query.isEmpty else {
            // Empty query: commands only, mailboxes come up as you type.
            return entries.filter { $0.group != "Mailboxes" && $0.group != Command.Group.developer.rawValue }
        }
        return entries.enumerated()
            .compactMap { i, e -> (PaletteEntry, Int, Int)? in
                guard let score = Self.paletteScore(query, title: e.title.lowercased(), subtitle: e.subtitle?.lowercased()) else { return nil }
                return (e, score, i)
            }
            // Ties keep table order, so commands stay ahead of mailboxes.
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.2 < $1.2 }
            .map(\.0)
    }

    /// Ranks what people mean first: a title that starts with the query, then a
    /// word that starts with it ("ar" → "Go to Archive"), then a plain
    /// substring, then a subtitle match, then a loose subsequence.
    static func paletteScore(_ query: String, title: String, subtitle: String?) -> Int? {
        if title.hasPrefix(query) { return 4000 - title.count }
        let words = title.split(separator: " ")
        if let w = words.firstIndex(where: { $0.hasPrefix(query) }) { return 3000 - 10 * w - title.count }
        if let r = title.range(of: query) { return 2000 - title.distance(from: title.startIndex, to: r.lowerBound) }
        if let subtitle, subtitle.split(separator: " ").contains(where: { $0.hasPrefix(query) }) { return 1500 }
        return fuzzyScore(query, in: title + " " + (subtitle ?? "")).map { min($0, 999) }
    }

    func paletteMove(_ delta: Int) {
        let count = paletteEntries.count
        guard count > 0 else { return }
        paletteIndex = min(max(paletteIndex + delta, 0), count - 1)
    }

    func paletteRun(_ entry: PaletteEntry? = nil) {
        let entries = paletteEntries
        guard let chosen = entry ?? (entries.indices.contains(paletteIndex) ? entries[paletteIndex] : nil) else { return }
        paletteVisible = false
        chosen.run()
    }

    /// Subsequence match. Rewards contiguous runs and matches at word starts,
    /// so "arc" ranks "Archive" above "Search mail".
    static func fuzzyScore(_ needle: String, in haystack: String) -> Int? {
        if haystack.contains(needle) {
            return 1000 - (haystack.range(of: needle).map { haystack.distance(from: haystack.startIndex, to: $0.lowerBound) } ?? 0)
        }
        var score = 0
        var run = 0
        var hi = haystack.startIndex
        var previous: Character = " "
        for ch in needle {
            var found = false
            while hi < haystack.endIndex {
                let h = haystack[hi]
                haystack.formIndex(after: &hi)
                if h == ch {
                    run += 1
                    score += 2 * run + (previous == " " ? 6 : 0)
                    previous = h
                    found = true
                    break
                }
                run = 0
                previous = h
            }
            if !found { return nil }
        }
        return score
    }

    static func icon(for role: MailboxRole) -> CentralIcon {
        switch role {
        case .inbox: .inbox
        case .starred: .starred
        case .snoozed: .snoozed
        case .scheduled: .outbox
        case .important: .important
        case .sent: .sent
        case .drafts: .drafts
        case .archive: .allMail
        case .spam: .spam
        case .trash: .trash
        case .label: .label
        case .folder: .folder
        }
    }
}
