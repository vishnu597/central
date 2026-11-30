import CentralMail
import Foundation

/// Formatters are expensive to build; the list asks for thousands of dates, so
/// each style is created once and reused.
enum Formatting {
    private static let time: DateFormatter = make("j:mm")
    private static let weekday: DateFormatter = make("EEE")
    private static let monthDay: DateFormatter = make("MMM d")
    private static let short: DateFormatter = make("M/d/yy")
    private static let full: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return f
    }()

    private static func make(_ template: String) -> DateFormatter {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate(template)
        return f
    }

    /// Compact list timestamp: `9:41`, `Tue`, `Nov 3`, `3/11/24`.
    static func listDate(_ date: Date, now: Date = .now) -> String {
        let cal = Calendar.current
        if cal.isDate(date, inSameDayAs: now) { return time.string(from: date) }
        if let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: now)).day, days < 6 {
            return weekday.string(from: date)
        }
        if cal.isDate(date, equalTo: now, toGranularity: .year) { return monthDay.string(from: date) }
        return short.string(from: date)
    }

    /// Reader timestamp: `Today at 9:41 AM`.
    static func readerDate(_ date: Date) -> String { full.string(from: date) }

    static func clock(_ date: Date) -> String { time.string(from: date) }

    private static let weekdayTime: DateFormatter = make("EEEjmm")

    /// A future moment (snooze, send later): `Tomorrow at 8:00 AM`, `Sat 9:00 AM`, `Dec 3, 2026 at 8:00 AM`.
    static func later(_ date: Date, now: Date = .now) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) || cal.isDateInTomorrow(date) { return full.string(from: date) }
        if let days = cal.dateComponents([.day], from: cal.startOfDay(for: now), to: cal.startOfDay(for: date)).day, days < 7 {
            return weekdayTime.string(from: date)
        }
        return full.string(from: date)
    }

    static func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }

    static func count(_ n: Int) -> String { n.formatted(.number) }

    static func people(_ people: [Person], limit: Int = 3) -> String {
        let names = people.prefix(limit).map(\.firstName)
        let extra = people.count - names.count
        return names.joined(separator: ", ") + (extra > 0 ? " +\(extra)" : "")
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
