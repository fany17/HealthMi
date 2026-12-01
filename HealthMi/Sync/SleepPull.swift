import Foundation

/// The API selects by cloud row time. The app selects sessions by wake time.
enum SleepPull {
    static func window(for range: SyncDateRange, now: Date) throws -> SyncDateRange {
        let calendar = SyncDateRange.calendar(in: range.timeZone)
        let previous = calendar.date(byAdding: .day, value: -1, to: range.start)!
        let next = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: range.end))!
        return try SyncDateRange(start: previous, end: min(next, now), timeZone: range.timeZone, now: now)
    }

    static func month(containing date: Date, zone: TimeZone, now: Date) throws -> SyncDateRange {
        let interval = SyncDateRange.calendar(in: zone).dateInterval(of: .month, for: date)!
        return try SyncDateRange(start: interval.start, end: min(interval.end.addingTimeInterval(-1), now),
                                 timeZone: zone, now: now)
    }

    static func missingStageDays(in range: SyncDateRange, items: [MiItem]) -> [Date] {
        let calendar = SyncDateRange.calendar(in: range.timeZone)
        let sessions = MiSleepSession.waking(MiParser.sleepSessions(items), in: range.closedRange)
        let covered = Set(sessions.filter { $0.segments.contains { $0.stage != .awake } }
            .map { calendar.startOfDay(for: $0.endAt) })
        var day = range.start
        var missing = [Date]()
        while day <= range.end {
            if !covered.contains(day) { missing.append(day) }
            day = calendar.date(byAdding: .day, value: 1, to: day)!
        }
        return missing
    }

    // Compare the payload rather than JSON formatting. Rows sharing a source
    // and timestamp may still describe a different sleep or a richer revision.
    static func normalized(_ item: MiItem) -> MiItem {
        var key = item
        if let data = item.valueData, let value = MiJSON.object(from: data) {
            key.valueData = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? data
        }
        return key
    }

    static func union(_ first: [MiItem], _ second: [MiItem]) -> [MiItem] {
        var seen = Set(first.map(normalized))
        return first + second.filter { seen.insert(normalized($0)).inserted }
    }
}
