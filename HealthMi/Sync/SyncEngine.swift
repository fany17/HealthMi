import Foundation
import HealthKit

/// 单次同步的结果摘要。
struct SyncOutcome: Sendable {
    let type: SyncDataType
    let fetched: Int
    let added: Int
    let highWater: Date
}

/// 同步引擎：取数 → 解析 → 映射 → 幂等写入。
///
/// 写法与已验证的 Python 工具保持一致：每次按类型从云端拉取时间区间数据，
/// 用 `HealthWriter` 按 externalID 去重后批量写入 HealthKit。
actor SyncEngine {
    let client: MiAPIClient
    private let writer: HealthWriter
    private let timeZone: TimeZone
    private var userId: String?

    /// 增量同步时与上次游标的重叠天数（弥补迟到数据）。
    private let overlapDays = 1

    /// sleep 数据缓存：sleep、respiratoryRate、hrv 三个类型共享同一份睡眠原始数据，
    /// 避免同一次同步中把 sleep key 下载三遍。按 (startTime, endTime) 命中缓存。
    private var sleepCache: (startTime: Int, endTime: Int, items: [MiItem], verified: Bool)?
    private var sleepFailure: (startTime: Int, endTime: Int, error: Error)?
    private var verifyBackfillSleep = false

    init(client: MiAPIClient = MiAPIClient(), writer: HealthWriter = HealthWriter(), timeZone: TimeZone = MiRegion.current.timeZone) {
        self.client = client
        self.writer = writer
        self.timeZone = timeZone
    }

    /// 清除内部缓存，在一次同步会话开始前调用。
    func clearCache() {
        sleepCache = nil
        sleepFailure = nil
    }

    func beginRun(background: Bool, incremental: Bool = true) async {
        clearCache()
        verifyBackfillSleep = !background && !incremental
        await client.beginRun(background: background, incremental: incremental)
    }

    func requestCounts() async -> RequestCounts { await client.requestCounts() }

    /// 获取睡眠原始数据，带缓存（相同时间窗口只下载一次）。
    private func fetchSleepData(startTime: Int, endTime: Int, now: Date, verify: Bool = false) async throws -> [MiItem] {
        // The cloud filters by row time, while the user selects nights by wake day.
        let calendar = SyncDateRange.calendar(in: timeZone)
        let first = Date(timeIntervalSince1970: Double(startTime))
        let end = Date(timeIntervalSince1970: Double(endTime))
        let range = try SyncDateRange(start: first, end: end, timeZone: timeZone, now: now)
        let window = try SleepPull.window(for: range, now: now)
        let lower = window.startTime, upper = window.endTime
        let verifyDays = verify && verifyBackfillSleep
        if let cache = sleepCache, cache.startTime == startTime, cache.endTime == endTime, !verifyDays || cache.verified {
            return cache.items
        }
        if let failure = sleepFailure, failure.startTime == startTime, failure.endTime == endTime {
            throw failure.error
        }
        do {
            let singleDay = calendar.isDate(first, inSameDayAs: end)
            var items = try await client.fetchData(key: "sleep", startTime: lower, endTime: upper,
                                                   paddedSingleDay: singleDay)
            if verifyDays && !singleDay {
                var additional: [MiItem] = []
                for day in SleepPull.missingStageDays(in: range, items: items) {
                    try await Task.sleep(nanoseconds: 200_000_000)
                    let selected = try SyncDateRange(start: day, end: day, timeZone: timeZone, now: now)
                    let short = try SleepPull.window(for: selected, now: now)
                    guard short != window else { continue }
                    let rows = try await client.fetchData(key: "sleep", startTime: short.startTime,
                                                          endTime: short.endTime, paddedSingleDay: true)
                    additional.append(contentsOf: rows)
                }
                items = SleepPull.union(items, additional)
            }
            // Keep valid raw rows available to HRV/respiratory rate even if the
            // independent sleep-completeness check fails for this same window.
            sleepCache = (startTime, endTime, items, false)
            if verifyDays {
                let reports = try await client.fetchSleepDailyReports(in: range)
                try SleepPull.validateReports(reports, against: items, in: range)
            }
            sleepCache = (startTime, endTime, items, verifyDays)
            return items
        } catch {
            // 同一轮睡眠/呼吸率/HRV 查询失败也复用，避免重复拉到 200 页后再次失败。
            sleepFailure = (startTime, endTime, error)
            throw error
        }
    }

    /// 登录并校验凭据。
    func connect(userId: String, passToken: String) async throws {
        try await client.connect(userId: userId, passToken: passToken)
        self.userId = userId
    }

    /// 同步一类数据。
    /// - Parameters:
    ///   - highWater: 上次游标；`nil` 表示首次同步
    ///   - backfillDays: 回填天数（仅在无游标或 `forceBackfill` 时生效）
    ///   - forceBackfill: 为 true 时忽略游标，按 `backfillDays` 重新拉取历史
    func sync(
        type: SyncDataType, highWater: Date?, backfillDays: Int, forceBackfill: Bool = false,
        range: SyncDateRange? = nil, now: Date = Date()
    ) async throws -> SyncOutcome {
        try Task.checkCancellation()
        let (_, cutoff, startTime, endTime) = syncWindow(
            highWater: highWater, backfillDays: backfillDays, forceBackfill: forceBackfill, range: range, now: now
        )
        guard startTime <= endTime else { throw SyncDateRange.RangeError.reversed }
        // 查重/替换与云端查询使用同一日边界，覆盖首日零点到原始 start 之间的数据。
        let queryStart = Date(timeIntervalSince1970: Double(startTime))
        let queryEnd = Date(timeIntervalSince1970: Double(endTime))

        // 运动记录用 HKWorkoutBuilder 单独写入（不走通用分组保存）
        if type == .workouts {
            return try await syncWorkouts(
                startTime: startTime, endTime: endTime, start: queryStart, end: queryEnd,
                forceBackfill: forceBackfill, highWater: cutoff
            )
        }

        let groups = try await fetchAndMap(type: type, startTime: startTime, endTime: endTime, now: now)

        try Task.checkCancellation()
        var added = 0
        var fetched = 0
        for group in groups {
            try Task.checkCancellation()
            // 云端按睡眠会话时间选中记录时，首段可能在查询日之前；查重必须覆盖完整片段。
            let samples = group.objects.compactMap { $0 as? HKSample }
            let existingStart = min(queryStart, samples.map(\.startDate).min() ?? queryStart)
            let existingEnd = max(queryEnd, samples.map(\.endDate).max() ?? queryEnd)
            if forceBackfill || type == .sleep || type == .heartRate {
                added += try await writer.replace(
                    group.objects, ofType: group.sampleType, start: existingStart, end: existingEnd,
                    refreshExisting: forceBackfill
                )
            } else {
                let existing = try await writer.existingExternalIDs(
                    ofType: group.sampleType, start: existingStart, end: existingEnd
                )
                let fresh = group.objects.filter { object in
                    guard let uuid = object.metadata?[HKMetadataKeyExternalUUID] as? String else {
                        return true
                    }
                    return !existing.contains(uuid)
                }
                try Task.checkCancellation()
                try await writer.save(fresh)
                added += fresh.count
            }
            fetched += group.objects.count
        }

        try Task.checkCancellation()
        return SyncOutcome(type: type, fetched: fetched, added: added, highWater: cutoff)
    }

    /// 压力数据同步：从云端拉取 stress key，返回解析后的压力样本。
    /// 压力数据无 HealthKit 对应类型，由 AppModel 写入 SwiftData。
    /// - Returns: (压力样本列表, 同步结果摘要, 实际云端查询范围)
    func syncStress(
        highWater: Date?, backfillDays: Int, forceBackfill: Bool = false,
        range: SyncDateRange? = nil, now: Date = Date()
    ) async throws -> (samples: [MiStressSample], outcome: SyncOutcome, range: ClosedRange<Date>) {
        try Task.checkCancellation()
        let (_, cutoff, startTime, endTime) = syncWindow(
            highWater: highWater, backfillDays: backfillDays, forceBackfill: forceBackfill, range: range, now: now
        )
        let items = try await client.fetchData(key: "stress", startTime: startTime, endTime: endTime)
        try Task.checkCancellation()
        let samples = MiParser.stressSamples(items)
        let range = Date(timeIntervalSince1970: Double(startTime))...Date(timeIntervalSince1970: Double(endTime))
        return (samples, SyncOutcome(type: .stress, fetched: samples.count, added: 0, highWater: cutoff), range)
    }

    // MARK: - 窗口计算

    func syncWindow(
        highWater: Date?, backfillDays: Int, forceBackfill: Bool,
        range: SyncDateRange? = nil, now: Date = Date()
    ) -> (start: Date, end: Date, startTime: Int, endTime: Int) {
        if let range, forceBackfill {
            return (range.start, range.end, range.startTime, range.endTime)
        }
        let calendar = SyncDateRange.calendar(in: timeZone)
        if let highWater, !forceBackfill {
            let start = calendar.date(byAdding: .day, value: -overlapDays, to: highWater)!
            let endOfDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))!
            return (start, now, Int(calendar.startOfDay(for: start).timeIntervalSince1970), Int(endOfDay.timeIntervalSince1970) - 1)
        }
        let selected = SyncDateRange.recent(days: backfillDays, timeZone: timeZone, now: now)
        return (selected.start, now, selected.startTime, selected.endTime)
    }

    // MARK: - 取数与映射

    private struct HKGroup {
        let sampleType: HKSampleType
        let objects: [HKObject]
    }

    private func fetchAndMap(type: SyncDataType, startTime: Int, endTime: Int, now: Date) async throws -> [HKGroup] {
        let wakeWindow = Date(timeIntervalSince1970: Double(startTime))...Date(timeIntervalSince1970: Double(endTime))
        switch type {
        case .dailyActivity:
            let steps = try await client.fetchData(key: "steps", startTime: startTime, endTime: endTime)
            let calories = try await client.fetchData(key: "calories", startTime: startTime, endTime: endTime)
            let samples = MiParser.dailyActivity(stepsItems: steps, calorieItems: calories)
                .flatMap(TypeMapper.dailyActivitySamples)
            return groupBySampleType(samples)

        case .heartRate:
            let hr = try await client.fetchData(key: "heart_rate", startTime: startTime, endTime: endTime)
            let resting = try await client.fetchData(key: "resting_heart_rate", startTime: startTime, endTime: endTime)
            let samples = MiParser.heartRateSamples(hr, restingItems: resting)
                .compactMap(TypeMapper.heartRateSample)
            return groupBySampleType(samples)

        case .sleep:
            let items = try await fetchSleepData(startTime: startTime, endTime: endTime, now: now, verify: true)
            let sessions = MiSleepSession.waking(MiParser.sleepSessions(items), in: wakeWindow)
            let samples = sessions.flatMap(TypeMapper.sleepSamples)
            return groupBySampleType(samples)

        case .spo2:
            let items = try await client.fetchData(key: "spo2", startTime: startTime, endTime: endTime)
            let samples = MiParser.spo2Samples(items).compactMap(TypeMapper.spo2Sample)
            return groupBySampleType(samples)

        case .respiratoryRate:
            // 呼吸频率数据来自睡眠记录的 avg_breath，按睡眠时段各写一条样本
            let items = try await fetchSleepData(startTime: startTime, endTime: endTime, now: now)
            let samples = MiParser.respiratoryRateSamples(items)
                .filter { wakeWindow.contains($0.endAt) }
                .compactMap(TypeMapper.respiratoryRateSample)
            return groupBySampleType(samples)

        case .hrv:
            // HRV 数据来自睡眠记录的 avg_hrv / hrv_median，按睡眠时段各写一条样本
            let items = try await fetchSleepData(startTime: startTime, endTime: endTime, now: now)
            let samples = MiParser.hrvSamples(items)
                .filter { wakeWindow.contains($0.endAt) }
                .compactMap(TypeMapper.hrvSample)
            return groupBySampleType(samples)

        case .bodyMeasurements:
            let items = try await client.fetchData(key: "weight", startTime: startTime, endTime: endTime)
            let samples = MiParser.bodyMeasurements(items).flatMap(TypeMapper.bodyMeasurementSamples)
            return groupBySampleType(samples)

        case .stress:
            // 压力数据不走 HealthKit，由 syncStress 方法处理
            return []

        case .workouts:
            // 不会走到这里：sync() 已将运动路由到 syncWorkouts（HKWorkoutBuilder 专用）
            return []
        }
    }

    /// 运动记录：取数 → 生成草稿 → 用 HKWorkoutBuilder 逐条写入（按 externalUUID 去重）。
    private func syncWorkouts(
        startTime: Int, endTime: Int, start: Date, end: Date, forceBackfill: Bool, highWater: Date
    ) async throws -> SyncOutcome {
        let items = try await client.fetchSportRecords(startTime: startTime, endTime: endTime)
        let drafts = MiParser.workouts(items).compactMap(TypeMapper.workoutDraft)
        let workoutType = HKObjectType.workoutType() as HKSampleType
        let existing = try await writer.existingExternalIDs(ofType: workoutType, start: start, end: end)

        var added = 0
        var seen = Set<String>()
        for draft in drafts where seen.insert(draft.externalUUID).inserted {
            try Task.checkCancellation()
            if forceBackfill {
                try await writer.replaceWorkout(draft)
                added += 1
            } else if !existing.contains(draft.externalUUID) {
                _ = try await writer.saveWorkout(draft)
                added += 1
            }
        }
        try Task.checkCancellation()
        return SyncOutcome(type: .workouts, fetched: drafts.count, added: added, highWater: highWater)
    }

    /// 按 HealthKit 样本类型分组（同一个同步批次内的不同 HK 类型需要分别去重）。
    private func groupBySampleType(_ samples: [HKSample]) -> [HKGroup] {
        Dictionary(grouping: samples, by: { $0.sampleType })
            .map { type, values in
                var seen = Set<String>()
                let unique = values.filter { sample in
                    guard let id = sample.metadata?[HKMetadataKeyExternalUUID] as? String else { return true }
                    return seen.insert(id).inserted
                }
                return HKGroup(sampleType: type, objects: unique)
            }
    }
}
