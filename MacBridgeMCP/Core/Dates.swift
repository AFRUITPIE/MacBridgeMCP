import Foundation

/// Date parsing and formatting shared across integrations.
///
/// Accepted inputs:
/// - `2026-11-27T09:00:00-08:00` or `...Z` — an absolute instant
/// - `2026-11-27T09:00` — a wall-clock time in the request's time zone
/// - `2026-11-27` — a calendar date (start of day when an instant is needed)
enum DateCodec {
    struct Parsed: Equatable, Sendable {
        var year: Int
        var month: Int
        var day: Int
        var hour: Int?
        var minute: Int?
        var second: Int?
        var offsetSeconds: Int?

        var hasTime: Bool { hour != nil }

        var isoDate: String {
            String(format: "%04d-%02d-%02d", year, month, day)
        }
    }

    private nonisolated(unsafe) static let isoPattern =
        /^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.\d+)?)?)?(Z|[+-]\d{2}:?\d{2})?$/

    private nonisolated(unsafe) static let yearlessPattern = /^--(\d{2})-(\d{2})$/

    static func parse(_ raw: String, field: String) throws -> Parsed {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = trimmed.wholeMatch(of: isoPattern),
              let year = Int(match.output.1),
              let month = Int(match.output.2),
              let day = Int(match.output.3) else {
            throw ToolError.invalid(
                "“\(field)” must be an ISO 8601 date (2026-11-27), local date-time (2026-11-27T09:00), or date-time with offset (2026-11-27T09:00:00-08:00)."
            )
        }

        let hour = match.output.4.flatMap { Int($0) }
        let minute = match.output.5.flatMap { Int($0) }
        let second = match.output.6.flatMap { Int($0) }

        var offsetSeconds: Int?
        if let offsetToken = match.output.7 {
            if offsetToken == "Z" {
                offsetSeconds = 0
            } else {
                let sign = offsetToken.hasPrefix("-") ? -1 : 1
                let digits = offsetToken.dropFirst().replacingOccurrences(of: ":", with: "")
                guard digits.count == 4,
                      let offsetHours = Int(digits.prefix(2)),
                      let offsetMinutes = Int(digits.suffix(2)),
                      (0...23).contains(offsetHours),
                      (0...59).contains(offsetMinutes) else {
                    throw ToolError.invalid("“\(field)” has an invalid time zone offset.")
                }
                offsetSeconds = sign * (offsetHours * 3600 + offsetMinutes * 60)
            }
            if hour == nil {
                throw ToolError.invalid("“\(field)”: an offset requires a time.")
            }
        }

        guard (1...12).contains(month),
              (1...31).contains(day),
              (0...23).contains(hour ?? 0),
              (0...59).contains(minute ?? 0),
              (0...60).contains(second ?? 0) else {
            throw ToolError.invalid("“\(field)” is not a valid date.")
        }

        // Reject dates like 2026-02-30 instead of silently rolling over.
        let gmtCalendar = calendar(.gmt)
        let components = DateComponents(year: year, month: month, day: day)
        guard let date = gmtCalendar.date(from: components),
              gmtCalendar.component(.year, from: date) == year,
              gmtCalendar.component(.month, from: date) == month,
              gmtCalendar.component(.day, from: date) == day else {
            throw ToolError.invalid("“\(field)” is not a valid calendar date.")
        }

        return Parsed(
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second,
            offsetSeconds: offsetSeconds
        )
    }

    /// Parses either `YYYY-MM-DD` or RFC 6350 yearless `--MM-DD` (used for contact birthdays).
    static func parseBirthday(_ raw: String, field: String) throws -> DateComponents {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = trimmed.wholeMatch(of: yearlessPattern),
           let month = Int(match.output.1),
           let day = Int(match.output.2) {
            // Validate against a leap year (2000) so --02-29 is accepted while --02-30 is rejected.
            let gmtCalendar = calendar(.gmt)
            let check = DateComponents(year: 2000, month: month, day: day)
            guard (1...12).contains(month),
                  (1...31).contains(day),
                  let date = gmtCalendar.date(from: check),
                  gmtCalendar.component(.month, from: date) == month,
                  gmtCalendar.component(.day, from: date) == day else {
                throw ToolError.invalid("“\(field)” is not a valid calendar date.")
            }
            return DateComponents(month: month, day: day)
        }
        let parsed = try parse(trimmed, field: field)
        guard !parsed.hasTime else {
            throw ToolError.invalid("“\(field)” must be a date (YYYY-MM-DD or --MM-DD).")
        }
        return DateComponents(year: parsed.year, month: parsed.month, day: parsed.day)
    }

    static func timeZone(_ identifier: String?) throws -> TimeZone {
        guard let identifier else { return .current }
        guard let zone = TimeZone(identifier: identifier) else {
            throw ToolError.invalid("Unknown time zone “\(identifier)”. Use an IANA name such as “Europe/London”.")
        }
        return zone
    }

    static func calendar(_ tz: TimeZone) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        return cal
    }

    /// Resolves to an instant. Wall-clock values use `tz`; DST gaps resolve forward,
    /// repeated hours resolve to the first occurrence.
    static func instant(_ raw: String, field: String, tz: TimeZone) throws -> Date {
        let parsed = try parse(raw, field: field)
        return try instant(parsed, field: field, tz: tz)
    }

    static func instant(_ parsed: Parsed, field: String, tz: TimeZone) throws -> Date {
        let zone = parsed.offsetSeconds.flatMap { TimeZone(secondsFromGMT: $0) } ?? tz
        let components = DateComponents(
            year: parsed.year,
            month: parsed.month,
            day: parsed.day,
            hour: parsed.hour ?? 0,
            minute: parsed.minute ?? 0,
            second: parsed.second ?? 0
        )
        guard let date = calendar(zone).date(from: components) else {
            throw ToolError.invalid("“\(field)” is not a valid date.")
        }
        return date
    }

    /// Exclusive upper-bound instant for range ends: date-only inputs advance to the start
    /// of the next day in `tz` so the entire specified date is included.
    static func exclusiveRangeEnd(_ raw: String, field: String, tz: TimeZone) throws -> Date {
        let parsed = try parse(raw, field: field)
        let base = try instant(parsed, field: field, tz: tz)
        guard !parsed.hasTime else { return base }
        guard let nextDay = calendar(tz).date(byAdding: .day, value: 1, to: base) else {
            throw ToolError.invalid("“\(field)” is out of range.")
        }
        return nextDay
    }

    static func dateComponentsDateOnly(_ parsed: Parsed) -> DateComponents {
        DateComponents(calendar: Calendar(identifier: .gregorian), year: parsed.year, month: parsed.month, day: parsed.day)
    }

    // MARK: Formatting

    static func iso(_ date: Date, tz: TimeZone) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: tz))
    }

    static func dateOnly(_ date: Date, tz: TimeZone) -> String {
        let components = calendar(tz).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }

    static func dateOnly(_ components: DateComponents) -> String? {
        guard let year = components.year, let month = components.month, let day = components.day else { return nil }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    static func hhmm(_ components: DateComponents) -> String? {
        guard let hour = components.hour else { return nil }
        return String(format: "%02d:%02d", hour, components.minute ?? 0)
    }

    /// Parses `HH:mm` into minutes after midnight.
    static func minutesOfDay(_ raw: String, field: String) throws -> Int {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard parts.count == 2,
              parts[0].count <= 2,
              parts[1].count == 2,
              let hour = Int(parts[0]),
              let minute = Int(parts[1]),
              (0...24).contains(hour),
              (0...59).contains(minute),
              hour * 60 + minute <= 1440 else {
            throw ToolError.invalid("“\(field)” must be a time like “09:00”.")
        }
        return hour * 60 + minute
    }
}
