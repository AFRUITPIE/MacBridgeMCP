public import Foundation

/// A date or date-time the assistant passed, before it is resolved in a time zone.
///
/// Accepted forms:
/// - `2026-11-27` — a calendar date
/// - `2026-11-27T09:00` (seconds and fractions optional) — wall-clock time in the request's time zone
/// - `2026-11-27T09:00:00-08:00` or `…Z` — an absolute instant
public struct DateInput: Sendable, Equatable {
    public var year: Int
    public var month: Int
    public var day: Int
    public var hour: Int?
    public var minute: Int?
    public var second: Int?
    /// Seconds east of GMT, when the input carried an offset.
    public var offset: Int?

    public var hasTime: Bool { hour != nil }

    public var dateComponents: DateComponents {
        DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
    }

    /// `YYYY-MM-DD`.
    public var isoDate: String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    nonisolated(unsafe) private static let pattern =
        /^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.\d+)?)?)?(Z|[+-]\d{2}:?\d{2})?$/

    public init(parsing raw: String, argument: String) throws(ToolError) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let formats = "a date (2026-11-27), a local date-time (2026-11-27T09:00), or a date-time with offset (2026-11-27T09:00:00-08:00)"
        guard let match = text.wholeMatch(of: Self.pattern),
            let year = Int(match.output.1), let month = Int(match.output.2), let day = Int(match.output.3)
        else {
            throw .invalidArgument("“\(argument)” must be \(formats).")
        }
        self.year = year
        self.month = month
        self.day = day
        hour = match.output.4.flatMap { Int($0) }
        minute = match.output.5.flatMap { Int($0) }
        second = match.output.6.flatMap { Int($0) }

        if let token = match.output.7 {
            guard hour != nil else { throw .invalidArgument("“\(argument)”: a time zone offset needs a time.") }
            if token == "Z" {
                offset = 0
            } else {
                let digits = token.dropFirst().filter(\.isNumber)
                guard digits.count == 4, let hours = Int(digits.prefix(2)), let minutes = Int(digits.suffix(2)),
                    hours <= 18, minutes <= 59
                else {
                    throw .invalidArgument("“\(argument)” has an invalid time zone offset.")
                }
                offset = (token.hasPrefix("-") ? -1 : 1) * (hours * 3600 + minutes * 60)
            }
        }

        guard (0...23).contains(hour ?? 0), (0...59).contains(minute ?? 0), (0...59).contains(second ?? 0) else {
            throw .invalidArgument("“\(argument)” has an invalid time.")
        }
        // Reject dates such as 2026-02-30 instead of rolling them over.
        guard Self.isValidDate(year: year, month: month, day: day) else {
            throw .invalidArgument("“\(argument)” is not a valid calendar date.")
        }
    }

    static func isValidDate(year: Int, month: Int, day: Int) -> Bool {
        let calendar = Calendar.gregorian(in: .gmt)
        guard (1...12).contains(month), (1...31).contains(day),
            let date = calendar.date(from: DateComponents(year: year, month: month, day: day))
        else { return false }
        let check = calendar.dateComponents([.year, .month, .day], from: date)
        return check.year == year && check.month == month && check.day == day
    }

    /// The instant this input names. Inputs without an offset use `timeZone`;
    /// date-only inputs mean the start of that day. In a DST gap the time moves
    /// forward; in a repeated hour the first occurrence wins.
    public func instant(in timeZone: TimeZone) -> Date {
        let zone = offset.flatMap(TimeZone.init(secondsFromGMT:)) ?? timeZone
        let calendar = Calendar.gregorian(in: zone)
        var components = dateComponents
        components.hour = hour ?? 0
        components.minute = minute ?? 0
        components.second = second ?? 0
        // Components were validated in init, so this only fails for out-of-range years.
        return calendar.date(from: components) ?? Date(timeIntervalSince1970: 0)
    }

    /// An exclusive range end: a date-only input becomes the start of the next day,
    /// so `end: 2026-11-27` includes all of the 27th.
    public func exclusiveEnd(in timeZone: TimeZone) -> Date {
        let start = instant(in: timeZone)
        guard !hasTime else { return start }
        return Calendar.gregorian(in: timeZone).date(byAdding: .day, value: 1, to: start) ?? start
    }
}

extension DateInput: Decodable {
    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        let argument = decoder.codingPath.map(\.stringValue).joined(separator: ".")
        try self.init(parsing: raw, argument: argument)
    }
}

/// A time of day, `HH:mm`, from 00:00 to 24:00.
public struct TimeOfDay: Sendable, Equatable, Comparable, Decodable {
    public var minutes: Int

    public init(minutes: Int) {
        self.minutes = minutes
    }

    public init(parsing raw: String, argument: String) throws(ToolError) {
        let parts = raw.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard parts.count == 2, (1...2).contains(parts[0].count), parts[1].count == 2,
            let hour = Int(parts[0]), let minute = Int(parts[1]),
            (0...24).contains(hour), (0...59).contains(minute), hour * 60 + minute <= 1440
        else {
            throw .invalidArgument("“\(argument)” must be a time like “09:00”.")
        }
        minutes = hour * 60 + minute
    }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        try self.init(parsing: raw, argument: decoder.codingPath.map(\.stringValue).joined(separator: "."))
    }

    public static func < (lhs: TimeOfDay, rhs: TimeOfDay) -> Bool { lhs.minutes < rhs.minutes }
}

extension Calendar {
    /// A Gregorian calendar fixed to `timeZone`, independent of the user's calendar settings.
    public static func gregorian(in timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }
}

/// Formatting for tool output.
public enum DateOutput {
    /// RFC 3339 with the zone's offset, such as `2026-11-27T09:00:00-08:00` (`Z` for UTC).
    public static func instant(_ date: Date, in timeZone: TimeZone) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZoneSeparator: .colon, timeZone: timeZone))
    }

    /// `YYYY-MM-DD` for the day containing `date` in `timeZone`.
    public static func day(_ date: Date, in timeZone: TimeZone) -> String {
        let parts = Calendar.gregorian(in: timeZone).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public static func day(_ components: DateComponents) -> String? {
        guard let year = components.year, let month = components.month, let day = components.day else { return nil }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    public static func time(_ components: DateComponents) -> String? {
        guard let hour = components.hour else { return nil }
        return String(format: "%02d:%02d", hour, components.minute ?? 0)
    }
}
