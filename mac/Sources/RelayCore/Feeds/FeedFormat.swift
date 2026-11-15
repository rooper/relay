import Foundation

/// The v1 `Fmt` date and size wording, usable off the main thread.
///
/// An instance owns its formatters and is NOT shared between threads: each
/// feed queue makes its own (formatters are created once, then reused).
public final class FeedFormat {
    public let calendar: Calendar
    private let time: DateFormatter
    private let weekday: DateFormatter
    private let shortDate: DateFormatter
    private let medDate: DateFormatter
    private let fullDate: DateFormatter
    private let bytes: ByteCountFormatter

    public init(calendar: Calendar = .current, locale: Locale = .current) {
        self.calendar = calendar
        func make(_ setup: (DateFormatter) -> Void) -> DateFormatter {
            let f = DateFormatter()
            f.locale = locale
            f.calendar = calendar
            f.timeZone = calendar.timeZone
            setup(f)
            return f
        }
        time = make { $0.timeStyle = .short; $0.dateStyle = .none }
        weekday = make { $0.setLocalizedDateFormatFromTemplate("EEEE") }
        shortDate = make { $0.dateStyle = .short; $0.timeStyle = .none }
        medDate = make { $0.dateStyle = .medium; $0.timeStyle = .none }
        fullDate = make { $0.dateStyle = .full; $0.timeStyle = .short }
        bytes = ByteCountFormatter()
        bytes.countStyle = .file
    }

    /// Days from `date`'s local day to `now`'s (0 = same day).
    private func dayDistance(_ date: Date, _ now: Date) -> Int? {
        calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day
    }

    /// Sidebar style: "3:41 PM", "Yesterday", "Monday", "3/2/26" (v1 Fmt.listTime).
    public func listTime(_ date: Date, now: Date = Date()) -> String {
        let days = dayDistance(date, now)
        if days == 0 { return time.string(from: date) }
        if days == 1 { return "Yesterday" }
        if let days, days < 7 { return weekday.string(from: date) }
        return shortDate.string(from: date)
    }

    /// Thread separator style: "Today 3:41 PM", "Yesterday 9:02 AM",
    /// "Monday 4:00 PM", "Mar 3, 2026 at 4:00 PM" (v1 Fmt.separator).
    public func separator(_ date: Date, now: Date = Date()) -> String {
        let t = time.string(from: date)
        let days = dayDistance(date, now)
        if days == 0 { return "Today \(t)" }
        if days == 1 { return "Yesterday \(t)" }
        if let days, days < 7 { return "\(weekday.string(from: date)) \(t)" }
        return "\(medDate.string(from: date)) at \(t)"
    }

    /// Tooltip: "Tuesday, November 10, 2026 at 6:35 PM".
    public func full(_ date: Date) -> String { fullDate.string(from: date) }

    /// "2.4 MB".
    public func byteCount(_ n: Int64) -> String { bytes.string(fromByteCount: n) }

    public static func date(micros ts: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(ts) / 1_000_000) }
}

/// Where the feeds get the time (injectable so tests can cross midnight).
public struct FeedClock: Sendable {
    public var now: @Sendable () -> Date
    public var calendar: @Sendable () -> Calendar

    public init(now: @escaping @Sendable () -> Date, calendar: @escaping @Sendable () -> Calendar) {
        self.now = now
        self.calendar = calendar
    }

    public static let system = FeedClock(now: { Date() }, calendar: { Calendar.current })

    /// The next local midnight after `date`.
    public func nextMidnight(after date: Date) -> Date {
        let cal = calendar()
        let start = cal.startOfDay(for: date)
        return cal.date(byAdding: .day, value: 1, to: start) ?? date.addingTimeInterval(24 * 3600)
    }
}
