import Foundation

/// The API selects by cloud row time. The app selects sessions by wake time.
enum SleepPull {
    static func reportWindow(for range: SyncDateRange) -> (start: Int, end: Int) {
        let local = SyncDateRange.calendar(in: range.timeZone)
        let utc = SyncDateRange.calendar(in: TimeZone(secondsFromGMT: 0)!)
        let first = utc.date(from: local.dateComponents([.year, .month, .day], from: range.start))!
        let last = utc.date(from: local.dateComponents([.year, .month, .day], from: range.end))!
        return (Int(utc.date(byAdding: .day, value: -1, to: first)!.timeIntervalSince1970),
                Int(last.timeIntervalSince1970))
    }

    /// Summaries cannot supply the start/end of a missing deep/light/REM stage.
    /// Fail before writing or checkpointing when the report proves a session or
    /// stage timeline is missing. Absence from BOTH endpoints is not proof of loss.
    static func validateReports(_ reports: [MiItem], against items: [MiItem], in range: SyncDateRange) throws {
        let bounds = reportWindow(for: range)
        let sessions = MiSleepSession.reconciled(MiParser.sleepSessions(items))
        let utc = SyncDateRange.calendar(in: TimeZone(secondsFromGMT: 0)!)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = utc.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        var gaps = Set<String>()
        for report in reports {
            guard let time = report.time else { throw MiAPIError.invalidResponse("睡眠日报缺少日期") }
            guard time > bounds.start && time <= bounds.end else { continue }
            guard let value = report.valueData.flatMap(MiJSON.object),
                  let total = MiJSON.int(value["total_duration"]), total >= 0 else {
                throw MiAPIError.invalidResponse("睡眠日报缺少有效的总时长")
            }
            guard total > 0 else { continue }
            let day = formatter.string(from: Date(timeIntervalSince1970: Double(time)))
            guard let details = value["segment_details"] as? [[String: Any]], !details.isEmpty else {
                gaps.insert(day)
                continue
            }
            for detail in details {
                guard let start = MiJSON.int(detail["bedtime"]), let end = MiJSON.int(detail["wake_up_time"]),
                      start > 0, end > start, end < 100_000_000_000 else {
                    throw MiAPIError.invalidResponse("睡眠日报会话缺少有效的起止时间")
                }
                let lower = Date(timeIntervalSince1970: Double(start))
                let upper = Date(timeIntervalSince1970: Double(end))
                // Report times are absolute seconds; timezone is metadata, not an offset to apply again.
                let matching = sessions.filter { $0.startAt <= lower && $0.endAt >= upper }
                guard !matching.isEmpty else { gaps.insert(day); continue }
                for (key, stage) in [("sleep_deep_duration", MiSleepSegment.Stage.deep),
                                     ("sleep_light_duration", .light), ("sleep_rem_duration", .rem)] {
                    guard let minutes = MiJSON.int(detail[key]), minutes >= 0 else {
                        throw MiAPIError.invalidResponse("睡眠日报分期总时长无效")
                    }
                    guard minutes > 0 else { continue } // A genuine unstaged nap is valid.
                    let intervals = matching.flatMap(\.segments).filter { $0.stage == stage }
                        .map { (max(lower, $0.startAt), min(upper, $0.endAt)) }
                        .filter { $0.1 > $0.0 }.sorted { $0.0 < $1.0 }
                    var covered: TimeInterval = 0
                    var last = lower
                    for (a, b) in intervals {
                        covered += max(0, b.timeIntervalSince(max(last, a)))
                        last = max(last, b)
                    }
                    // Allow one minute of rounding per aggregate stage, never an entirely absent stage.
                    if covered == 0 || covered + 60 < Double(minutes) * 60 { gaps.insert(day) }
                }
            }
        }
        guard gaps.isEmpty else {
            let days = gaps.sorted()
            let label = days.prefix(5).joined(separator: "、") + (days.count > 5 ? "等 \(days.count) 天" : "")
            throw MiAPIError.invalidResponse("小米日报确认有睡眠，但原始会话或分期未齐（\(label)）。本段未标记完成；请在小米运动健康完成云同步后重试。")
        }
    }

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
