import HealthKit
import Foundation

/// 最近一段时间的健康摘要（用于 App 内回显已同步的数据）。
struct HealthSummary: Sendable {
    var stepCount: Double?
    var sleepMinutes: Double?
    var avgHeartRate: Double?
    var avgRespiratoryRate: Double?
    var avgHRV: Double?
}

/// 单日趋势数据点（用于 Charts）。
struct DailyTrend: Identifiable, Sendable {
    let date: Date
    let stepCount: Double?
    let avgHeartRate: Double?
    let sleepMinutes: Double?
    let avgHRV: Double?

    var id: Date { date }
}

/// 从 HealthKit 读回摘要，让用户在 App 里直接看到已同步的数据。
enum HealthKitReader {
    static func ownSleep(from start: Date, to end: Date) async throws -> [HKCategorySample] {
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForSamples(withStart: start, end: end),
            HKQuery.predicateForObjects(from: HKSource.default())
        ])
        return try await query(HKCategoryType(.sleepAnalysis), predicate: predicate).compactMap { $0 as? HKCategorySample }
    }

    static func sleepDay(_ date: Date, calendar: Calendar) async throws -> SleepDay {
        let day = calendar.dateInterval(of: .day, for: date)!
        let predicate = HKQuery.predicateForSamples(withStart: day.start, end: day.end)
        let samples = try await query(HKCategoryType(.sleepAnalysis), predicate: predicate)
        let readings = samples.compactMap { object -> SleepDay.Reading? in
            guard let sample = object as? HKCategorySample, sample.endDate > sample.startDate,
                  let value = HKCategoryValueSleepAnalysis(rawValue: sample.value) else { return nil }
            let kind: SleepDay.Kind
            switch value {
            case .inBed: kind = .bed
            case .awake: kind = .awake
            case .asleepCore: kind = .core
            case .asleepDeep: kind = .deep
            case .asleepREM: kind = .rem
            case .asleepUnspecified: kind = .unspecified
            @unknown default: return nil
            }
            return SleepDay.Reading(id: sample.uuid, kind: kind,
                                    full: DateInterval(start: sample.startDate, end: sample.endDate),
                                    source: sample.sourceRevision.source.name)
        }
        return SleepDay(date: date, calendar: calendar, readings: readings)
    }

    /// 最近 7 天（含今天）的摘要。
    static func summary(days: Int = 7) async -> HealthSummary {
        let end = Date()
        let start = Calendar.current.date(byAdding: .day, value: -(days - 1), to: end) ?? end
        var summary = HealthSummary()
        summary.stepCount = try? await sum(
            .stepCount, unit: .count(), start: start, end: end
        )
        summary.avgHeartRate = try? await average(
            .heartRate, unit: .count().unitDivided(by: .minute()), start: start, end: end
        )
        summary.avgRespiratoryRate = try? await average(
            .respiratoryRate, unit: .count().unitDivided(by: .minute()), start: start, end: end
        )
        summary.avgHRV = try? await average(
            .heartRateVariabilitySDNN, unit: .secondUnit(with: .milli), start: start, end: end
        )
        summary.sleepMinutes = try? await dailySleep(start: Calendar.current.startOfDay(for: start), end: end).values.reduce(0, +)
        return summary
    }

    // MARK: - 按天趋势序列（用于 Charts）

    /// 最近 N 天每天的步数、心率、睡眠、HRV 趋势数据。
    static func trendSeries(days: Int = 7) async -> [DailyTrend] {
        let calendar = Calendar.current
        let now = Date()
        let start = calendar.date(byAdding: .day, value: -(days - 1), to: now) ?? now
        let dayStart = calendar.startOfDay(for: start)

        // 四个查询互相独立，用 async let 并行执行
        async let stepTask = dailyCollection(
            .stepCount, unit: .count(), start: dayStart, end: now, option: .cumulativeSum
        )
        async let hrTask = dailyCollection(
            .heartRate, unit: .count().unitDivided(by: .minute()), start: dayStart, end: now, option: .discreteAverage
        )
        async let hrvTask = dailyCollection(
            .heartRateVariabilitySDNN, unit: .secondUnit(with: .milli), start: dayStart, end: now, option: .discreteAverage
        )
        async let sleepTask = dailySleep(start: dayStart, end: now)

        let sleepMap = (try? await sleepTask) ?? [:]
        let stepMap: [Date: Double] = (try? await stepTask) ?? [:]
        let hrMap: [Date: Double] = (try? await hrTask) ?? [:]
        let hrvMap: [Date: Double] = (try? await hrvTask) ?? [:]

        var trends: [DailyTrend] = []
        for offset in 0..<days {
            let day = calendar.date(byAdding: .day, value: offset, to: dayStart) ?? dayStart
            trends.append(DailyTrend(
                date: day,
                stepCount: stepMap[day],
                avgHeartRate: hrMap[day],
                sleepMinutes: sleepMap[day],
                avgHRV: hrvMap[day]
            ))
        }
        return trends
    }

    /// 用 HKStatisticsCollectionQuery 按天分桶查询。
    private static func dailyCollection(
        _ identifier: HKQuantityTypeIdentifier, unit: HKUnit,
        start: Date, end: Date, option: HKStatisticsOptions
    ) async throws -> [Date: Double] {
        let calendar = Calendar.current
        let anchor = calendar.startOfDay(for: start)
        var result: [Date: Double] = [:]
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let predicate = HKQuery.predicateForSamples(withStart: start, end: end)
            let query = HKStatisticsCollectionQuery(
                quantityType: HKQuantityType(identifier),
                quantitySamplePredicate: predicate,
                options: option,
                anchorDate: anchor,
                intervalComponents: DateComponents(day: 1)
            )
            query.initialResultsHandler = { _, collection, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                collection?.enumerateStatistics(from: start, to: end) { stats, _ in
                    let value: Double?
                    if option == .cumulativeSum {
                        value = stats.sumQuantity()?.doubleValue(for: unit)
                    } else {
                        value = stats.averageQuantity()?.doubleValue(for: unit)
                    }
                    let day = calendar.startOfDay(for: stats.startDate)
                    if let value { result[day] = value }
                }
                continuation.resume()
            }
            HealthKitManager.healthStore.execute(query)
        }
        return result
    }

    /// HealthMi 的分期按同一会话的起床日汇总。其他来源没有可核对的会话时按自然日拆分。
    private static func dailySleep(start: Date, end: Date) async throws -> [Date: Double] {
        func read(from first: Date) async throws -> [HKCategorySample] {
            let predicate = HKQuery.predicateForSamples(withStart: first, end: end)
            return try await query(HKCategoryType(.sleepAnalysis), predicate: predicate).compactMap { $0 as? HKCategorySample }
        }
        func session(_ sample: HKCategorySample) -> String? {
            guard sample.sourceRevision.source == HKSource.default(),
                  let id = sample.metadata?[HKMetadataKeyExternalUUID] as? String else { return nil }
            return SleepSampleID.session(id)
        }
        var samples = try await read(from: start)
        let inBed = HKCategoryValueSleepAnalysis.inBed.rawValue
        let markers = samples.filter { $0.value == inBed && $0.endDate >= start && $0.endDate <= end && session($0) != nil }
        // The first visible morning can have entire stages before the query boundary.
        if let earliest = markers.map(\.startDate).min(), earliest < start { samples = try await read(from: earliest) }
        var beds: [String: [HKCategorySample]] = [:]
        for sample in samples where sample.value == inBed {
            if let id = session(sample) { beds[id, default: []].append(sample) }
        }
        let asleep = Set([HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue, HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                          HKCategoryValueSleepAnalysis.asleepDeep.rawValue, HKCategoryValueSleepAnalysis.asleepREM.rawValue])
        let stages = samples.filter { asleep.contains($0.value) && $0.endDate > $0.startDate }.map { stage in
            let markers = session(stage).flatMap { beds[$0] } ?? []
            let wake = markers.filter { $0.startDate <= stage.startDate && stage.endDate <= $0.endDate }.map(\.endDate).min()
            return (DateInterval(start: stage.startDate, end: stage.endDate), wake)
        }
        return sleepTotals(stages, start: start, end: end, calendar: .current)
    }

    /// Union overlapping time once. A verified wake day takes precedence over
    /// an ungrouped reading of the same minutes from another source.
    static func sleepTotals(_ stages: [(DateInterval, Date?)], start: Date, end: Date, calendar: Calendar) -> [Date: Double] {
        var events: [(time: Date, day: Date?, delta: Int)] = []
        for (span, wake) in stages {
            let lower = wake == nil ? max(start, span.start) : span.start
            let upper = min(span.end, end)
            guard lower < upper else { continue }
            let day = wake.map { calendar.startOfDay(for: $0) }
            events.append((lower, day, 1))
            events.append((upper, day, -1))
        }
        var totals: [Date: Double] = [:]
        var activeDays: [Date: Int] = [:]
        var ungrouped = 0
        var previous: Date?
        for event in events.sorted(by: { $0.time < $1.time }) {
            if let first = previous, first < event.time {
                if let wake = activeDays.keys.min() {
                    if wake >= calendar.startOfDay(for: start) && wake <= end {
                        totals[wake, default: 0] += event.time.timeIntervalSince(first) / 60
                    }
                } else if ungrouped > 0 {
                    var point = max(start, first)
                    while point < event.time {
                        let day = calendar.dateInterval(of: .day, for: point)!
                        let cutoff = min(day.end, event.time)
                        totals[day.start, default: 0] += cutoff.timeIntervalSince(point) / 60
                        point = cutoff
                    }
                }
            }
            if let day = event.day {
                activeDays[day, default: 0] += event.delta
                if activeDays[day] == 0 { activeDays.removeValue(forKey: day) }
            } else { ungrouped += event.delta }
            previous = event.time
        }
        return totals
    }

    private static func sum(
        _ identifier: HKQuantityTypeIdentifier, unit: HKUnit, start: Date, end: Date
    ) async throws -> Double? {
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end)
        let stats = try await statistics(
            for: HKQuantityType(identifier), predicate: predicate, options: .cumulativeSum
        )
        return stats.sumQuantity()?.doubleValue(for: unit)
    }

    private static func average(
        _ identifier: HKQuantityTypeIdentifier, unit: HKUnit, start: Date, end: Date
    ) async throws -> Double? {
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end)
        let stats = try await statistics(
            for: HKQuantityType(identifier), predicate: predicate, options: .discreteAverage
        )
        return stats.averageQuantity()?.doubleValue(for: unit)
    }

    // MARK: - 底层查询

    private static func statistics(
        for type: HKQuantityType, predicate: NSPredicate, options: HKStatisticsOptions
    ) async throws -> HKStatistics {
        try await withCheckedThrowingContinuation { continuation in
            let query = HKStatisticsQuery(
                quantityType: type,
                quantitySamplePredicate: predicate,
                options: options
            ) { _, statistics, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let statistics {
                    continuation.resume(returning: statistics)
                } else {
                    continuation.resume(throwing: HealthKitReaderError.noStatistics)
                }
            }
            HealthKitManager.healthStore.execute(query)
        }
    }

    private static func query(_ type: HKObjectType, predicate: NSPredicate) async throws -> [HKObject] {
        try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: type as! HKSampleType, predicate: predicate,
                limit: HKObjectQueryNoLimit, sortDescriptors: nil
            ) { _, samples, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: samples ?? [])
                }
            }
            HealthKitManager.healthStore.execute(query)
        }
    }

    enum HealthKitReaderError: LocalizedError {
        case noStatistics
        var errorDescription: String? { "没有可用的统计数据" }
    }
}
