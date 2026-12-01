import Foundation
import HealthKit

struct SleepWindowResult: Sendable {
    let label: String
    let rows: [MiItem]
    let pages: Int
    let target: [MiItem: Int]
    let unassigned: Int
    let parsed: Int
    let sessions: Int
    let scoredDays: [Int]

    init(window: SyncDateRange, rows: [MiItem], pages: Int, night: SyncDateRange) {
        self.label = window.label
        self.rows = rows
        self.pages = pages
        var target = [MiItem: Int](), unassigned = 0
        var scoreDays = Set<Int>()
        let cal = SyncDateRange.calendar(in: night.timeZone)
        let month = cal.dateInterval(of: .month, for: night.start)!
        for row in rows {
            let fields = row.valueData.flatMap(MiJSON.object) ?? [:]
            guard let seconds = MiParser.sleepWakeTime(row, payload: fields), seconds > 0 else {
                unassigned += 1
                continue
            }
            let wake = Date(timeIntervalSince1970: Double(seconds))
            if night.closedRange.contains(wake) { target[SleepPull.normalized(row), default: 0] += 1 }
            if wake >= month.start, wake < month.end,
               let score = MiJSON.int(fields["score"]) ?? MiJSON.int(fields["sleep_score"]), (1...100).contains(score) {
                scoreDays.insert(cal.component(.day, from: wake))
            }
        }
        self.target = target
        self.unassigned = unassigned
        self.scoredDays = scoreDays.sorted()
        let parsed = MiParser.sleepSessions(rows)
        self.parsed = parsed.filter { night.closedRange.contains($0.endAt) && $0.startAt < $0.endAt }.count
        self.sessions = MiSleepSession.waking(parsed, in: night.closedRange).count
    }

    func uniqueRowCount(comparedTo other: Self) -> Int {
        target.reduce(0) { $0 + max(0, $1.value - (other.target[$1.key] ?? 0)) }
    }
}

struct SleepReadback {
    let matched: Int
    let protected: Int
    let missing: [HKCategorySample]
}

enum SleepNightAudit {
    static func fetch(_ range: SyncDateRange, night: SyncDateRange, client: MiAPIClient) async throws -> SleepWindowResult {
        let before = await client.requestCounts().pages
        let rows = try await client.fetchData(key: "sleep", startTime: range.startTime, endTime: range.endTime,
                                              paddedSingleDay: true)
        try Task.checkCancellation()
        let after = await client.requestCounts().pages
        return SleepWindowResult(window: range, rows: rows, pages: after - before, night: night)
    }

    static func samples(short: SleepWindowResult, wide: SleepWindowResult, night: SyncDateRange) -> [HKCategorySample] {
        let rows = SleepPull.union(short.rows, wide.rows)
        let nights = MiSleepSession.waking(MiParser.sleepSessions(rows), in: night.closedRange)
        var seen = Set<String>()
        return nights.flatMap(TypeMapper.sleepSamples).filter {
            guard let id = $0.metadata?[HKMetadataKeyExternalUUID] as? String else { return false }
            return seen.insert(id).inserted
        }
    }

    static func compare(expected: [HKCategorySample], existing: [HKCategorySample]) -> SleepReadback {
        let bed = HKCategoryValueSleepAnalysis.inBed.rawValue
        var matched = 0, protected = 0, missing = [HKCategorySample]()
        for sample in expected {
            let id = sample.metadata?[HKMetadataKeyExternalUUID] as? String
            let exact = existing.contains { old in
                let prior = old.metadata?[HKMetadataKeyExternalUUID] as? String
                guard old.startDate == sample.startDate, old.endDate == sample.endDate, old.value == sample.value,
                      let id, let prior else { return false }
                return id == prior || (sample.value == bed && SleepSampleID.isBed(prior)
                    && SleepSampleID.session(prior) == SleepSampleID.session(id))
            }
            if exact { matched += 1; continue }
            // A read-only check never mutates old samples. A subsequent explicit
            // repair only appends intervals that cannot conflict with stored detail.
            let overlaps = existing.contains { old in
                (id != nil && old.metadata?[HKMetadataKeyExternalUUID] as? String == id)
                    || ((old.value == bed) == (sample.value == bed)
                        && old.startDate < sample.endDate && sample.startDate < old.endDate)
            }
            if overlaps { protected += 1 } else { missing.append(sample) }
        }
        return SleepReadback(matched: matched, protected: protected, missing: missing)
    }

    static func readback(_ expected: [HKCategorySample], night: SyncDateRange) async throws -> SleepReadback {
        guard !expected.isEmpty else { return compare(expected: [], existing: []) }
        let from = min(night.start, expected.map(\.startDate).min()!)
        let to = max(night.end, expected.map(\.endDate).max()!)
        let existing = try await HealthKitReader.ownSleep(from: from, to: to)
        try Task.checkCancellation()
        return compare(expected: expected, existing: existing)
    }
}

extension AppModel {
    func sleepAuditClient(region: MiRegion, userID: String) async throws -> MiAPIClient {
        guard let cred = CredentialStore.load(), cred.userId == userID, region == .current else {
            throw AppError.noCredentials
        }
        if connected, engineRegion == region, let engine, let client = try? await engine.client.independentSession() {
            return client
        }
        let client = MiAPIClient(region: region)
        try await client.connect(userId: cred.userId, passToken: cred.passToken)
        return client
    }
}
