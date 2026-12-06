import Foundation
import MacBridgeCore

enum Weekday: String, Decodable, CaseIterable, Sendable {
    case mon, tue, wed, thu, fri, sat, sun

    /// `Calendar` weekday numbers: Sunday is 1.
    var number: Int {
        switch self {
        case .sun: 1
        case .mon: 2
        case .tue: 3
        case .wed: 4
        case .thu: 5
        case .fri: 6
        case .sat: 7
        }
    }
}

/// Free-slot arithmetic, separate from EventKit so it can be tested directly.
struct FreeTimeFinder {
    var range: Range<Date>
    var calendar: Calendar
    var workingHours: (start: TimeOfDay, end: TimeOfDay)
    var workingDays: Set<Weekday>
    var minimumDuration: TimeInterval
    var limit: Int

    /// Working-hours windows inside the range, day by day.
    func windows() -> [Range<Date>] {
        let days = Set(workingDays.map(\.number))
        var windows: [Range<Date>] = []
        var day = calendar.startOfDay(for: range.lowerBound)
        while day < range.upperBound {
            if days.contains(calendar.component(.weekday, from: day)),
                let start = time(workingHours.start, on: day),
                let end = time(workingHours.end, on: day)
            {
                let lower = max(start, range.lowerBound)
                let upper = min(end, range.upperBound)
                if lower < upper { windows.append(lower..<upper) }
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return windows
    }

    /// The instant `time` on `day`; 24:00 is the start of the next day.
    /// In a DST gap the time moves forward, as Calendar does.
    func time(_ time: TimeOfDay, on day: Date) -> Date? {
        if time.minutes == 24 * 60 { return calendar.date(byAdding: .day, value: 1, to: day) }
        var components = calendar.dateComponents([.year, .month, .day], from: day)
        components.hour = time.minutes / 60
        components.minute = time.minutes % 60
        return calendar.date(from: components)
    }

    /// Free intervals of at least `minimumDuration`, and whether more were cut off by `limit`.
    func slots(busy: [Range<Date>]) -> (slots: [Range<Date>], truncated: Bool) {
        let merged = merge(busy)
        var slots: [Range<Date>] = []
        for window in windows() {
            var cursor = window.lowerBound
            for interval in merged where interval.upperBound > cursor && interval.lowerBound < window.upperBound {
                if interval.lowerBound.timeIntervalSince(cursor) >= minimumDuration {
                    if slots.count == limit { return (slots, true) }
                    slots.append(cursor..<interval.lowerBound)
                }
                cursor = max(cursor, interval.upperBound)
            }
            if window.upperBound.timeIntervalSince(cursor) >= minimumDuration {
                if slots.count == limit { return (slots, true) }
                slots.append(cursor..<window.upperBound)
            }
        }
        return (slots, false)
    }

    private func merge(_ intervals: [Range<Date>]) -> [Range<Date>] {
        var merged: [Range<Date>] = []
        for interval in intervals.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, interval.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, interval.upperBound)
            } else {
                merged.append(interval)
            }
        }
        return merged
    }
}

extension CalendarService {
    struct FreeTimeInput: ToolInput {
        var start: DateInput
        var end: DateInput
        var durationMinutes: Int
        var calendarIds: [String]?
        var workingHoursStart: TimeOfDay?
        var workingHoursEnd: TimeOfDay?
        var workingDays: [Weekday]?
        var allDayEventsBlock: Bool?
        var timeZone: String?
        var limit: Int?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case start, end
            case durationMinutes = "duration_minutes"
            case calendarIds = "calendar_ids"
            case workingHoursStart = "working_hours_start"
            case workingHoursEnd = "working_hours_end"
            case workingDays = "working_days"
            case allDayEventsBlock = "all_day_events_block"
            case timeZone = "time_zone"
            case limit
        }

        static let schema = Schema.object(nil, [
            "start": .string("Range start: a date or date-time."),
            "end": .string("Range end, exclusive. A date includes that whole day. At most 62 days after start."),
            "duration_minutes": .integer("Minimum slot length in minutes.", min: 5, max: 1440),
            "calendar_ids": CalendarFields.calendarIDs,
            "working_hours_start": .string("Earliest time of day, HH:mm (default 09:00)."),
            "working_hours_end": .string("Latest time of day, HH:mm, up to 24:00 (default 17:00)."),
            "working_days": .array(of: .string(nil, oneOf: Weekday.allCases.map(\.rawValue)), "Days to search (default mon–fri).", minItems: 1, maxItems: 7),
            "all_day_events_block": .boolean("Whether busy all-day events block the whole day (default false)."),
            "time_zone": .timeZone,
            "limit": .integer("Maximum slots to return (default 20).", min: 1, max: 100),
        ], required: ["start", "end", "duration_minutes"])
    }

    var findFreeTime: ToolDefinition {
        ToolDefinition(
            "calendar_find_free_time",
            title: "Find free time",
            description: "Finds free slots across shared calendars within working hours. Event titles are never returned. Events marked free, canceled or declined don't block time.",
            integration: .calendar,
            access: .read,
            input: FreeTimeInput.self
        ) { input, context in
            let grant = try await ready(context, .read)
            let zone = try context.timeZone(input.timeZone)
            let (start, end) = try range(input.start, input.end, zone: zone, maxDays: Self.maxFreeTimeDays)
            let hours = (input.workingHoursStart ?? TimeOfDay(minutes: 9 * 60), input.workingHoursEnd ?? TimeOfDay(minutes: 17 * 60))
            guard hours.0 < hours.1 else { throw ToolError.invalidArgument("“working_hours_end” must be after “working_hours_start”.") }

            let scope = try grant.scope(input.calendarIds, noun: "calendar", in: .calendar)
            let ids = scope.intersection(try await sharedCalendars(grant).keys)
            let events = ids.isEmpty ? [] : try await backendCall("Reading events") {
                try await backend.occurrences(in: ids, from: start, to: end)
            }
            let allDayBlocks = input.allDayEventsBlock ?? false
            let busy = events
                .filter { ids.contains($0.calendarID) && $0.blocksTime && (allDayBlocks || !$0.isAllDay) }
                .map { $0.start..<max($0.start, $0.end) }

            let finder = FreeTimeFinder(
                range: start..<end,
                calendar: .gregorian(in: zone),
                workingHours: hours,
                workingDays: Set(input.workingDays ?? [.mon, .tue, .wed, .thu, .fri]),
                minimumDuration: TimeInterval(input.durationMinutes * 60),
                limit: input.limit ?? Paging.defaultLimit
            )
            let (slots, truncated) = finder.slots(busy: busy)
            struct Slot: Encodable { var start: String; var end: String; var durationMinutes: Int }
            struct Output: Encodable { var slots: [Slot]; var truncated: Bool; var timeZone: String }
            let output = Output(
                slots: slots.map {
                    Slot(start: DateOutput.instant($0.lowerBound, in: zone), end: DateOutput.instant($0.upperBound, in: zone),
                         durationMinutes: Int($0.upperBound.timeIntervalSince($0.lowerBound) / 60))
                },
                truncated: truncated,
                timeZone: zone.identifier
            )
            return try .encoding(output, summary: "\(plural(slots.count, "free slot")) of at least \(input.durationMinutes) minutes\(truncated ? " (more available; narrow the range or raise limit)" : "").")
        }
    }
}
