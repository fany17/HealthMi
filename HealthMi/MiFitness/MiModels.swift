import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif

// MARK: - 解析中间类型（actor 边界内安全传递）

/// 小米云端返回的原始条目（已抽取出通用字段，`value` 保留为 JSON 数据）。
/// 对应 Python 端 item：`{time, zone_offset, zone_name, sid, key, category, value}`。
struct MiItem: Sendable, Hashable {
    var time: Int?
    var zoneOffset: Int?
    var zoneName: String?
    var sid: String?
    var key: String?
    var category: String?
    /// `value` 字段的 JSON 数据（字典已序列化，字符串按原样编码）。
    var valueData: Data?
}

/// 一页数据 + 分页游标。
struct MiDataPage: Sendable {
    let items: [MiItem]
    let hasMore: Bool
    let nextKey: String?
}

// MARK: - 业务模型（均与已确认的 pydantic 字段对应）

struct MiDailyActivity: Sendable, Identifiable, Hashable {
    let date: String // YYYY-MM-DD
    let steps: Int
    let distanceM: Double
    let activeKcal: Double
    let timezone: String
    var id: String { "mi_fitness_activity_\(date)" }
}

struct MiSleepSegment: Sendable, Identifiable, Hashable {
    enum Stage: String, Sendable {
        case deep, light, rem, awake
    }
    let startAt: Date
    let endAt: Date
    let stage: Stage
    var id: String { "\(startAt.timeIntervalSince1970)_\(endAt.timeIntervalSince1970)" }
    var minutes: Int { max(0, Int((endAt.timeIntervalSince(startAt) / 60).rounded())) }
}

struct MiSleepSession: Sendable, Identifiable, Hashable {
    let sleepId: String
    let startAt: Date
    let endAt: Date
    let durationMinutes: Int
    let timeAsleepMinutes: Int
    let timeAwakeMinutes: Int
    let sleepScore: Int?
    let isNap: Bool
    /// 原始分期段（带精确起止时间），供 HealthKit 精细写入。
    let segments: [MiSleepSegment]
    var id: String { "mi_fitness_sleep_\(sleepId)" }

    /// Multiple cloud rows can describe the same session. Start with the snapshot
    /// with the most covered seconds, then fill disjoint gaps from the other rows.
    static func reconciled(_ sessions: [Self]) -> [Self] {
        Dictionary(grouping: sessions.filter { $0.endAt > $0.startAt }, by: \.sleepId).values
            .flatMap { SleepSampleID.overlappingGroups($0, start: \.startAt, end: \.endAt) }
            .map { rows in
            guard rows.count > 1 else { return rows[0] }
            func coverage(_ session: Self) -> TimeInterval {
                var end = Date.distantPast
                var seconds: TimeInterval = 0
                for stage in session.segments.sorted(by: { $0.startAt < $1.startAt }) {
                    seconds += max(0, stage.endAt.timeIntervalSince(max(end, stage.startAt)))
                    end = max(end, stage.endAt)
                }
                return seconds
            }
            let ranked = rows.enumerated().map { (index: $0.offset, row: $0.element, seconds: coverage($0.element)) }
                .sorted { a, b in
                    if a.seconds != b.seconds { return a.seconds > b.seconds }
                    if a.row.endAt != b.row.endAt { return a.row.endAt > b.row.endAt }
                    return a.index > b.index
                }
            let best = ranked[0].row
            var stages = best.segments
            for other in ranked.dropFirst() {
                let known = stages.sorted { $0.startAt < $1.startAt }
                var index = 0
                for stage in other.row.segments.sorted(by: { $0.startAt < $1.startAt })
                    where stage.startAt >= best.startAt && stage.endAt <= best.endAt {
                    while index < known.count && known[index].endAt <= stage.startAt { index += 1 }
                    if index == known.count || known[index].startAt >= stage.endAt { stages.append(stage) }
                }
            }
            return Self(sleepId: best.sleepId, startAt: best.startAt, endAt: best.endAt,
                        durationMinutes: best.durationMinutes, timeAsleepMinutes: best.timeAsleepMinutes,
                        timeAwakeMinutes: best.timeAwakeMinutes, sleepScore: best.sleepScore, isNap: best.isNap,
                        segments: stages)
        }.sorted { $0.startAt == $1.startAt ? $0.sleepId < $1.sleepId : $0.startAt < $1.startAt }
    }

    static func waking(_ sessions: [Self], in window: ClosedRange<Date>) -> [Self] {
        reconciled(sessions).filter { window.contains($0.endAt) }
    }

    /// 各分期累计分钟数（与 Python `stages` 聚合一致）。
    var stageSummary: [MiSleepSegment.Stage: Int] {
        Dictionary(grouping: segments, by: \.stage).mapValues { segs in
            segs.reduce(0) { $0 + $1.minutes }
        }
    }
}

/// Match the entire session ID, including sensors whose names contain underscores.
enum SleepSampleID {
    /// Interval endpoints are half-open. Touching beds can be separate sleeps.
    static func overlappingGroups<T>(_ values: [T], start: KeyPath<T, Date>, end: KeyPath<T, Date>) -> [[T]] {
        var groups: [[T]] = []
        var latest = Date.distantPast
        for value in values.sorted(by: { $0[keyPath: start] < $1[keyPath: start] }) {
            if groups.isEmpty || value[keyPath: start] >= latest {
                groups.append([value])
                latest = value[keyPath: end]
            } else {
                groups[groups.count - 1].append(value)
                latest = max(latest, value[keyPath: end])
            }
        }
        return groups
    }

    static func isBed(_ id: String) -> Bool {
        if id.hasSuffix("_inBed") { return true }
        guard let last = id.lastIndex(of: "_"), Int(id[id.index(after: last)...]) != nil else { return false }
        return id[..<last].hasSuffix("_inBed")
    }

    static func session(_ id: String) -> String? {
        guard id.hasPrefix("mi_fitness_sleep_"), let last = id.lastIndex(of: "_") else { return nil }
        let suffix = id[id.index(after: last)...]
        if suffix == "inBed" { return String(id[..<last]) }
        guard Int(suffix) != nil, let stage = id[..<last].lastIndex(of: "_") else { return nil }
        let kind = String(id[id.index(after: stage)..<last])
        guard kind == "inBed" || MiSleepSegment.Stage(rawValue: kind) != nil else { return nil }
        return String(id[..<stage])
    }
}

struct MiHeartRateSample: Sendable, Identifiable, Hashable {
    enum SampleType: String, Sendable {
        case resting, active, passive, workout
    }
    let timestamp: Date
    let bpm: Int
    let sampleType: SampleType
    var id: String { "mi_fitness_hr_\(Int(timestamp.timeIntervalSince1970))_\(sampleType.rawValue)" }
}

struct MiSpO2Sample: Sendable, Identifiable, Hashable {
    let timestamp: Date
    let spo2Pct: Int
    var id: String { "mi_fitness_spo2_\(Int(timestamp.timeIntervalSince1970))" }
}

struct MiStressSample: Sendable, Identifiable, Hashable {
    let timestamp: Date
    let stressScore: Int
    var id: String { "mi_fitness_stress_\(Int(timestamp.timeIntervalSince1970))" }
}

/// 睡眠平均呼吸频率（来自睡眠记录的 `avg_breath` 字段）。
struct MiRespiratoryRateSample: Sendable, Identifiable, Hashable {
    let sleepId: String
    let startAt: Date
    let endAt: Date
    let breathsPerMinute: Int
    var id: String { "mi_fitness_respiratory_\(sleepId)" }
}

/// 睡眠心率变异性（来自睡眠记录的 `avg_hrv` / `hrv_median`，单位毫秒）。
struct MiHRVSample: Sendable, Identifiable, Hashable {
    let sleepId: String
    let startAt: Date
    let endAt: Date
    let sdnnMs: Int
    var id: String { "mi_fitness_hrv_\(sleepId)" }
}

struct MiBodyMeasurement: Sendable, Identifiable, Hashable {
    let timestamp: Date
    let weightKg: Double
    let bmi: Double?
    let bodyFatPct: Double?
    let muscleMassKg: Double?
    let waterPct: Double?
    let boneMassKg: Double?
    let visceralFatScore: Int?
    let basalMetabolismKcal: Int?
    let metabolicAge: Int?
    var id: String { "mi_fitness_weight_\(Int(timestamp.timeIntervalSince1970))" }
}

struct MiWorkout: Sendable, Identifiable, Hashable {
    let workoutId: String
    let activityType: String
    let startAt: Date
    let endAt: Date
    let durationMinutes: Int
    let distanceM: Double?
    let caloriesKcal: Double?
    let avgHeartRateBpm: Int?
    let maxHeartRateBpm: Int?
    let totalSteps: Int?
    var id: String { "mi_fitness_workout_\(workoutId)" }
}

// MARK: - JSON 安全取值工具（对应 Python 端宽容解析）

enum MiJSON {
    static func object(from data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func array(from data: Data) -> [[String: Any]]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    }

    static func int(_ value: Any?) -> Int? {
        guard let number = double(value), abs(number) <= 9_007_199_254_740_991 else { return nil }
        return Int(number)
    }

    static func double(_ value: Any?) -> Double? {
        let number = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
        return number.flatMap { $0.isFinite ? $0 : nil }
    }

    /// Control fields (status and numeric cursors) cannot default to success.
    static func controlInteger(_ value: Any?) -> Int? {
        if let n = value as? NSNumber {
#if canImport(CoreFoundation)
            guard CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
#else
            guard n !== NSNumber(value: true), n !== NSNumber(value: false) else { return nil }
#endif
            return Int(n.stringValue)
        }
        return (value as? String).flatMap(Int.init)
    }

    static func bool(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        if let s = value as? String { return s == "true" || s == "1" }
        return nil
    }

    static func string(_ value: Any?) -> String? {
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }
}
