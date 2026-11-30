import Foundation

/// Quick choices for snooze and "Send later". Each resolves to a concrete date relative to
/// `now` in the user's calendar; pure, so it's tested with a fixed clock and time zone.
public enum SchedulePreset: String, CaseIterable, Sendable, Identifiable {
    /// A few hours from now, on the hour. Not offered late in the evening.
    case laterToday
    /// Tomorrow at 8:00.
    case tomorrowMorning
    /// Tomorrow at 13:00.
    case tomorrowAfternoon
    /// The coming Saturday at 9:00 (next week's, once the weekend has started).
    case thisWeekend
    /// The coming Monday at 8:00.
    case nextWeek

    public var id: String { rawValue }

    public static let snoozeChoices: [SchedulePreset] = [.laterToday, .tomorrowMorning, .thisWeekend, .nextWeek]
    public static let sendLaterChoices: [SchedulePreset] = [.laterToday, .tomorrowMorning, .tomorrowAfternoon, .nextWeek]

    /// Hours added for "Later today" before rounding up to the hour.
    static let laterTodayHours = 3
    /// "Later today" isn't offered when it would land after this hour.
    static let laterTodayLatestHour = 21

    public func title(now: Date = .now, calendar: Calendar = .current) -> String {
        switch self {
        case .laterToday: "Later today"
        case .tomorrowMorning: "Tomorrow morning"
        case .tomorrowAfternoon: "Tomorrow afternoon"
        case .thisWeekend: calendar.isDateInWeekend(now) ? "Next weekend" : "This weekend"
        case .nextWeek: "Next week"
        }
    }

    /// The moment this preset means right now, or `nil` when it isn't offered (e.g. "Later
    /// today" at 22:00). Always strictly after `now`.
    public func date(now: Date = .now, calendar: Calendar = .current) -> Date? {
        switch self {
        case .laterToday:
            guard let later = calendar.date(byAdding: .hour, value: Self.laterTodayHours, to: now),
                  let hour = calendar.dateInterval(of: .hour, for: later) else { return nil }
            let rounded = hour.start == later ? later : hour.end
            guard calendar.isDate(rounded, inSameDayAs: now),
                  calendar.component(.hour, from: rounded) <= Self.laterTodayLatestHour else { return nil }
            return rounded
        case .tomorrowMorning: return tomorrow(at: 8, now: now, calendar: calendar)
        case .tomorrowAfternoon: return tomorrow(at: 13, now: now, calendar: calendar)
        case .thisWeekend: return next(weekday: 7, hour: 9, after: now, calendar: calendar, skipCurrentWeekend: true)
        case .nextWeek: return next(weekday: 2, hour: 8, after: now, calendar: calendar, skipCurrentWeekend: false)
        }
    }

    /// The presets on offer right now, with their dates.
    public static func available(_ presets: [SchedulePreset], now: Date = .now, calendar: Calendar = .current) -> [(SchedulePreset, Date)] {
        presets.compactMap { preset in preset.date(now: now, calendar: calendar).map { (preset, $0) } }
    }

    private func tomorrow(at hour: Int, now: Date, calendar: Calendar) -> Date? {
        guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) else { return nil }
        return calendar.date(bySettingHour: hour, minute: 0, second: 0, of: tomorrow)
    }

    private func next(weekday: Int, hour: Int, after now: Date, calendar: Calendar, skipCurrentWeekend: Bool) -> Date? {
        let match = DateComponents(hour: hour, minute: 0, second: 0, weekday: weekday)
        guard var date = calendar.nextDate(after: now, matching: match, matchingPolicy: .nextTime) else { return nil }
        // On a Saturday morning "this weekend" would be an hour away; snooze to next weekend instead.
        if skipCurrentWeekend, calendar.isDateInWeekend(now),
           let later = calendar.nextDate(after: date, matching: match, matchingPolicy: .nextTime) {
            date = later
        }
        return date
    }
}
