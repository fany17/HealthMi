import Foundation

struct SleepDay: Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case bed = "卧床", awake = "清醒", core = "核心", deep = "深睡", rem = "REM", unspecified = "未细分睡眠"
        var asleep: Bool { self != .bed && self != .awake }
    }

    struct Reading: Identifiable, Sendable {
        let id: UUID
        let kind: Kind
        let full: DateInterval
        let source: String
    }

    let interval: DateInterval
    let readings: [Reading]
    let calendar: Calendar

    init(date: Date, calendar: Calendar, readings: [Reading]) {
        let day = calendar.dateInterval(of: .day, for: date)!
        self.interval = day
        self.calendar = calendar
        self.readings = readings.filter { $0.full.duration > 0 && $0.full.start < day.end && $0.full.end > day.start }
            .sorted { ($0.full.start, $0.full.end, $0.kind.rawValue) < ($1.full.start, $1.full.end, $1.kind.rawValue) }
    }

    func merged(_ includes: (Kind) -> Bool) -> [DateInterval] {
        var result: [DateInterval] = []
        for reading in readings where includes(reading.kind) {
            let a = max(interval.start, reading.full.start)
            let b = min(interval.end, reading.full.end)
            if let last = result.last, a <= last.end {
                result[result.count - 1].end = max(last.end, b)
            } else {
                result.append(DateInterval(start: a, end: b))
            }
        }
        return result
    }

    func fraction(_ date: Date) -> Double {
        date.timeIntervalSince(interval.start) / interval.duration
    }

    /// Absolute hours traverse both occurrences of the repeated wall-clock hour.
    var ticks: [(date: Date, label: String)] {
        let hours = stride(from: interval.start.timeIntervalSince1970, to: interval.end.timeIntervalSince1970, by: 3600)
            .map { Date(timeIntervalSince1970: $0) }
        let repeated = Dictionary(grouping: hours, by: { calendar.component(.hour, from: $0) })
        return hours.compactMap { instant in
            let h = calendar.component(.hour, from: instant)
            if let occurrences = repeated[h], occurrences.count > 1 {
                return (instant, occurrences.first == instant ? "\(h)①" : "\(h)②")
            }
            return h.isMultiple(of: 6) ? (instant, "\(h)") : nil
        }
    }
}
