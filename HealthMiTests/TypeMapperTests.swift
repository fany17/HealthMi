import HealthKit
import XCTest
@testable import HealthMi

final class TypeMapperTests: XCTestCase {
    private let cn = TimeZone(secondsFromGMT: 8 * 3600)!
    private var calendar: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = cn; return c }

    private func day(_ y: Int, _ m: Int, _ d: Int, hour: Int = 0, minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: hour, minute: minute))!
    }

    func testDailyActivitySamples() throws {
        let activity = MiDailyActivity(
            date: "2026-08-10", steps: 8123, distanceM: 5200, activeKcal: 210, timezone: "Asia/Shanghai"
        )
        let samples = TypeMapper.dailyActivitySamples(activity)
        XCTAssertEqual(samples.count, 3)

        let steps = try XCTUnwrap(samples.first { $0.quantityType == HKQuantityType(.stepCount) })
        XCTAssertEqual(steps.quantity.doubleValue(for: .count()), 8123)
        XCTAssertEqual(steps.startDate, day(2026, 8, 10))
        XCTAssertEqual(steps.endDate, day(2026, 8, 11))
        XCTAssertEqual(steps.metadata?[HKMetadataKeyExternalUUID] as? String, "mi_fitness_steps_2026-08-10")

        let distance = try XCTUnwrap(samples.first { $0.quantityType == HKQuantityType(.distanceWalkingRunning) })
        XCTAssertEqual(distance.quantity.doubleValue(for: .meter()), 5200)

        let energy = try XCTUnwrap(samples.first { $0.quantityType == HKQuantityType(.activeEnergyBurned) })
        XCTAssertEqual(energy.quantity.doubleValue(for: .kilocalorie()), 210)
    }

    func testHeartRateResting() throws {
        let ts = day(2026, 8, 10, hour: 6)
        let resting = MiHeartRateSample(timestamp: ts, bpm: 55, sampleType: .resting)
        let sample = try XCTUnwrap(TypeMapper.heartRateSample(resting))
        XCTAssertEqual(sample.quantityType, HKQuantityType(.restingHeartRate))
        XCTAssertEqual(
            sample.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute())),
            55
        )
        XCTAssertEqual(
            sample.metadata?[HKMetadataKeyExternalUUID] as? String,
            "mi_fitness_resting_hr_\(Int(ts.timeIntervalSince1970))_\(resting.bpm)"
        )
    }

    func testSpo2FractionConversion() throws {
        let ts = day(2026, 8, 10, hour: 7)
        let sample = try XCTUnwrap(TypeMapper.spo2Sample(MiSpO2Sample(timestamp: ts, spo2Pct: 98)))
        XCTAssertEqual(sample.quantityType, HKQuantityType(.oxygenSaturation))
        // 98% → 0.98
        XCTAssertEqual(sample.quantity.doubleValue(for: .percent()), 0.98, accuracy: 0.0001)
    }

    func testBodyMeasurementConversion() throws {
        let ts = day(2026, 8, 10, hour: 8)
        let measurement = MiBodyMeasurement(
            timestamp: ts, weightKg: 70.5, bmi: 23.1, bodyFatPct: 20, muscleMassKg: 30.2,
            waterPct: 55, boneMassKg: nil, visceralFatScore: nil,
            basalMetabolismKcal: 1620, metabolicAge: 28
        )
        let samples = TypeMapper.bodyMeasurementSamples(measurement)
        XCTAssertEqual(samples.count, 5)

        let weight = try XCTUnwrap(samples.first { $0.quantityType == HKQuantityType(.bodyMass) })
        XCTAssertEqual(weight.quantity.doubleValue(for: .gramUnit(with: .kilo)), 70.5)

        let fat = try XCTUnwrap(samples.first { $0.quantityType == HKQuantityType(.bodyFatPercentage) })
        // 20% → 0.20
        XCTAssertEqual(fat.quantity.doubleValue(for: .percent()), 0.20, accuracy: 0.0001)

        let bmi = try XCTUnwrap(samples.first { $0.quantityType == HKQuantityType(.bodyMassIndex) })
        XCTAssertEqual(bmi.quantity.doubleValue(for: .count()), 23.1, accuracy: 0.0001)

        let muscle = try XCTUnwrap(samples.first { $0.quantityType == HKQuantityType(.leanBodyMass) })
        XCTAssertEqual(muscle.quantity.doubleValue(for: .gramUnit(with: .kilo)), 30.2)

        let bmr = try XCTUnwrap(samples.first { $0.quantityType == HKQuantityType(.basalEnergyBurned) })
        XCTAssertEqual(bmr.quantity.doubleValue(for: .kilocalorie()), 1620)
    }

    func testSleepSamples() throws {
        let start = day(2026, 8, 10, hour: 23, minute: 30)
        let end = day(2026, 8, 11, hour: 6, minute: 30)
        let session = MiSleepSession(
            sleepId: "123_456",
            startAt: start, endAt: end,
            durationMinutes: 420, timeAsleepMinutes: 380, timeAwakeMinutes: 40,
            sleepScore: 88, isNap: false,
            segments: [
                MiSleepSegment(startAt: start, endAt: start.addingTimeInterval(60), stage: .deep),
                MiSleepSegment(startAt: start.addingTimeInterval(60), endAt: start.addingTimeInterval(120), stage: .rem),
                MiSleepSegment(startAt: start.addingTimeInterval(120), endAt: start.addingTimeInterval(180), stage: .awake),
                MiSleepSegment(startAt: start.addingTimeInterval(180), endAt: start.addingTimeInterval(300), stage: .light),
            ]
        )
        let samples = TypeMapper.sleepSamples(session)
        // inBed + 4 个阶段段（不再写整晚 asleep 聚合样本）
        XCTAssertEqual(samples.count, 5)

        let inBed = try XCTUnwrap(samples.first {
            ($0.metadata?[HKMetadataKeyExternalUUID] as? String) == "mi_fitness_sleep_123_456_inBed_\(Int(start.timeIntervalSince1970))"
        })
        XCTAssertEqual(inBed.value, HKCategoryValueSleepAnalysis.inBed.rawValue)

        // deep 段应映射为 AsleepDeep
        let deepUUID = "mi_fitness_sleep_123_456_deep_\(Int(start.timeIntervalSince1970))"
        let deep = try XCTUnwrap(samples.first {
            ($0.metadata?[HKMetadataKeyExternalUUID] as? String) == deepUUID
        })
        XCTAssertEqual(deep.value, HKCategoryValueSleepAnalysis.asleepDeep.rawValue)
    }

    private func night(_ id: String, _ segments: [(Int, Int, MiSleepSegment.Stage)]) -> MiSleepSession {
        let start = day(2026, 8, 10, hour: 23)
        return MiSleepSession(sleepId: id, startAt: start, endAt: start.addingTimeInterval(7200),
                              durationMinutes: 120, timeAsleepMinutes: 120, timeAwakeMinutes: 0,
                              sleepScore: nil, isNap: false, segments: segments.map { a, b, kind in
            MiSleepSegment(startAt: start.addingTimeInterval(Double(a)),
                           endAt: start.addingTimeInterval(Double(b)), stage: kind)
        })
    }

    func testSummaryPartialAndFullSleepRevisionsOnlyTouchVerifiedSessionStages() throws {
        let id = "sensor_a_123"
        let old = TypeMapper.sleepSamples(night(id, [(0, 3600, .deep), (3600, 7200, .rem)]))
        let nap = TypeMapper.sleepSamples(night(id + "4", [(0, 1000, .light)]))
        let existing = old + nap
        let summary = TypeMapper.sleepSamples(night(id, []))
        let partial = TypeMapper.sleepSamples(night(id, [(0, 2000, .light)]))
        for incoming in [summary, partial] {
            let plan = HealthWriter.replacementPlan(incoming: incoming, existing: existing, refreshExisting: true)
            XCTAssertTrue(Set(plan.remove.map(\.uuid)).isSubset(of: [old[0].uuid]))
            XCTAssertTrue(plan.write.allSatisfy { ($0 as? HKCategorySample)?.value == HKCategoryValueSleepAnalysis.inBed.rawValue })
        }
        let revision = TypeMapper.sleepSamples(night(id, [(0, 5000, .deep), (5000, 7200, .light)]))
        let full = HealthWriter.replacementPlan(incoming: revision, existing: existing, refreshExisting: false)
        XCTAssertEqual(Set(full.remove.map(\.uuid)), Set(old.dropFirst().map(\.uuid)))
        XCTAssertEqual(Set(full.write.map(\.uuid)), Set(revision.dropFirst().map(\.uuid)))
        let repeatPlan = HealthWriter.replacementPlan(incoming: revision, existing: nap + revision, refreshExisting: false)
        XCTAssertTrue(repeatPlan.write.isEmpty && repeatPlan.remove.isEmpty)
        let recheck = HealthWriter.replacementPlan(incoming: revision, existing: nap + revision, refreshExisting: true)
        XCTAssertTrue(recheck.write.isEmpty && recheck.remove.isEmpty)
    }

    func testShortSleepStagesAndDisjointDetailSurviveDuplicateSnapshots() {
        let complete = night("sensor_1", [(0, 20, .deep), (20, 49, .rem), (49, 79, .awake), (90, 90, .light)])
        let other = night("sensor_1", [(0, 10, .rem), (100, 115, .light)])
        let summary = night("sensor_1", [])
        for rows in [[complete, other, summary], [summary, other, complete]] {
            let mapped = MiSleepSession.reconciled(rows).flatMap(TypeMapper.sleepSamples)
            XCTAssertEqual(mapped.dropFirst().map { Int($0.endDate.timeIntervalSince($0.startDate)) }.sorted(), [15, 20, 29, 30])
        }
    }

    func testLegacyHeartRateMatchesOnlyTheStoredBPMAndType() throws {
        let at = day(2026, 8, 10, hour: 6)
        for kind in [MiHeartRateSample.SampleType.passive, .resting] {
            let points = try [60, 61].map { bpm in
                try XCTUnwrap(TypeMapper.heartRateSample(.init(timestamp: at, bpm: bpm, sampleType: kind)))
            }
            let prefix = kind == .resting ? "mi_fitness_resting_hr" : "mi_fitness_hr"
            let legacy = HKQuantitySample(type: points[0].quantityType, quantity: points[0].quantity, start: at, end: at,
                                          metadata: [HKMetadataKeyExternalUUID: "\(prefix)_\(Int(at.timeIntervalSince1970))"])
            let first = HealthWriter.replacementPlan(incoming: points, existing: [legacy], refreshExisting: false)
            XCTAssertEqual(first.write.map(\.uuid), [points[1].uuid])
            XCTAssertTrue(first.remove.isEmpty)
            let rerun = HealthWriter.replacementPlan(incoming: points, existing: [legacy, points[1]], refreshExisting: false)
            XCTAssertTrue(rerun.write.isEmpty && rerun.remove.isEmpty)
        }
    }

    func testSleepSummaryCountsOverlapsOnceAndAssignsWholeNightToWakeDay() {
        let start = day(2026, 8, 10, hour: 23)
        let midnight = day(2026, 8, 11)
        let wake = day(2026, 8, 11, hour: 7)
        let end = day(2026, 8, 12)
        let full = DateInterval(start: start, end: wake)
        let duplicate = DateInterval(start: midnight, end: wake)
        XCTAssertEqual(HealthKitReader.sleepTotals([(full, wake), (duplicate, nil)], start: midnight, end: end, calendar: calendar),
                       [midnight: 480])
        XCTAssertEqual(HealthKitReader.sleepTotals([(full, nil), (duplicate, nil)], start: start, end: end, calendar: calendar),
                       [calendar.startOfDay(for: start): 60, midnight: 420])
    }

    func testSameKeyNapDoesNotReplaceLegacyBedAndRepeatsAreIdempotent() throws {
        let original = night("watch_a_1", [(0, 7200, .deep)])
        let old = HKCategorySample(type: HKCategoryType(.sleepAnalysis), value: HKCategoryValueSleepAnalysis.inBed.rawValue,
                                   start: original.startAt, end: original.endAt,
                                   metadata: [HKMetadataKeyExternalUUID: original.id + "_inBed"])
        let offset = 14.0 * 3600
        let nap = MiSleepSession(sleepId: original.sleepId, startAt: original.startAt.addingTimeInterval(offset),
                                 endAt: original.endAt.addingTimeInterval(offset), durationMinutes: 120,
                                 timeAsleepMinutes: 0, timeAwakeMinutes: 0, sleepScore: nil, isNap: true, segments: [])
        let both = [original, nap].flatMap(TypeMapper.sleepSamples)
        let existing = [old] + Array(TypeMapper.sleepSamples(original).dropFirst())
        let first = HealthWriter.replacementPlan(incoming: both, existing: existing, refreshExisting: true)
        XCTAssertEqual(first.write.count, 1)
        XCTAssertEqual(first.write.first?.startDate, nap.startAt)
        XCTAssertTrue(first.remove.isEmpty)
        let repeated = HealthWriter.replacementPlan(incoming: both, existing: existing + first.write, refreshExisting: true)
        XCTAssertTrue(repeated.write.isEmpty && repeated.remove.isEmpty)
    }

    func testNaturalDayClipsAndUnionsIndependentRingsOnClockChanges() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        for (month, d, hours) in [(3, 8, 23), (11, 1, 25)] {
            let t = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: month, day: d)))
            func reading(_ kind: SleepDay.Kind, _ start: Double, _ end: Double) -> SleepDay.Reading {
                .init(id: UUID(), kind: kind, full: DateInterval(start: t.addingTimeInterval(start), end: t.addingTimeInterval(end)), source: "Fixture")
            }
            let night = reading(.bed, -3600, 7200), nap = reading(.bed, 45000, 46800)
            let rem = reading(.rem, -900, 1800), deep = reading(.deep, 900, 3600)
            let result = SleepDay(date: t, calendar: cal, readings: [nap, rem, night, deep, night])
            XCTAssertEqual(result.interval.duration, Double(hours * 3600))
            XCTAssertEqual(result.merged { $0 == .bed }.map(\.duration), [7200, 1800])
            XCTAssertEqual(result.merged(\.asleep).map(\.duration), [3600])
            XCTAssertEqual(result.ticks.filter { $0.label.contains("①") || $0.label.contains("②") }.count, hours == 25 ? 2 : 0)
            XCTAssertTrue(SleepDay(date: t, calendar: cal, readings: [nap]).merged(\.asleep).isEmpty)
            XCTAssertTrue(SleepDay(date: t, calendar: cal, readings: [deep]).merged { $0 == .bed }.isEmpty)
        }
    }

    func testHRVSample() throws {
        let start = day(2026, 8, 10, hour: 23)
        let end = day(2026, 8, 11, hour: 6)
        let sample = MiHRVSample(sleepId: "s1", startAt: start, endAt: end, sdnnMs: 37)
        let hk = try XCTUnwrap(TypeMapper.hrvSample(sample))
        XCTAssertEqual(hk.quantityType, HKQuantityType(.heartRateVariabilitySDNN))
        XCTAssertEqual(hk.quantity.doubleValue(for: .secondUnit(with: .milli)), 37)
        XCTAssertEqual(hk.startDate, start)
        XCTAssertEqual(hk.endDate, end)
        XCTAssertEqual(hk.metadata?[HKMetadataKeyExternalUUID] as? String, "mi_fitness_hrv_s1")
    }

    func testRespiratoryRateSample() throws {
        let start = day(2026, 8, 10, hour: 23)
        let end = day(2026, 8, 11, hour: 6)
        let sample = MiRespiratoryRateSample(
            sleepId: "s1", startAt: start, endAt: end, breathsPerMinute: 16
        )
        let hk = try XCTUnwrap(TypeMapper.respiratoryRateSample(sample))
        XCTAssertEqual(hk.quantityType, HKQuantityType(.respiratoryRate))
        XCTAssertEqual(
            hk.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute())),
            16
        )
        XCTAssertEqual(hk.startDate, start)
        XCTAssertEqual(hk.endDate, end)
        XCTAssertEqual(hk.metadata?[HKMetadataKeyExternalUUID] as? String, "mi_fitness_respiratory_s1")
    }

    func testActivityTypeMapping() {
        XCTAssertEqual(TypeMapper.mapActivityType("跑步"), .running)
        XCTAssertEqual(TypeMapper.mapActivityType("Run"), .running)
        XCTAssertEqual(TypeMapper.mapActivityType("cycling"), .cycling)
        XCTAssertEqual(TypeMapper.mapActivityType("游泳"), .swimming)
        XCTAssertEqual(TypeMapper.mapActivityType("瑜伽"), .yoga)
        XCTAssertEqual(TypeMapper.mapActivityType("unknown sport"), .other)
    }
}
