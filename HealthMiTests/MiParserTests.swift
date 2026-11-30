import XCTest
@testable import HealthMi

/// 校验从 Python `iter_*` 移植的解析逻辑。
final class MiParserTests: XCTestCase {
    private func item(time: Int, zoneOffset: Int = 0, value: Any, sid: String? = nil, key: String? = nil) -> MiItem {
        let valueData: Data?
        if let dict = value as? [String: Any] {
            valueData = try? JSONSerialization.data(withJSONObject: dict)
        } else if let array = value as? [Any] {
            valueData = try? JSONSerialization.data(withJSONObject: array)
        } else if let string = value as? String {
            valueData = Data(string.utf8)
        } else {
            valueData = nil
        }
        return MiItem(time: time, zoneOffset: zoneOffset, zoneName: "Asia/Shanghai", sid: sid, key: key, category: nil, valueData: valueData)
    }

    func testDailyActivityAggregation() {
        // 同一天两条 steps 记录 + 一条 calories 记录
        let stepsItems = [
            item(time: 1_782_000_000, value: ["steps": 5000, "distance": 3000, "calories": 100]),
            item(time: 1_782_003_600, value: ["steps": 3000, "distance": 2000, "calories": 50]),
        ]
        let calorieItems = [
            item(time: 1_782_000_000, value: ["calories": 210]),
        ]
        let result = MiParser.dailyActivity(stepsItems: stepsItems, calorieItems: calorieItems)
        XCTAssertEqual(result.count, 1)
        let day = result[0]
        XCTAssertEqual(day.steps, 8000)
        XCTAssertEqual(day.distanceM, 5000)
        // calories 以 calories key 总量为准
        XCTAssertEqual(day.activeKcal, 210)
    }

    func testSleepStagesParsing() {
        let start = 1_782_000_000
        let value: [String: Any] = [
            "bedtime": start,
            "wake_up_time": start + 6 * 3600,
            "duration": 360,
            "score": 90,
            "is_nap": false,
            "items": [
                ["start_time": start, "end_time": start + 3600, "state": 2],        // deep（实测映射）
                ["start_time": start + 3600, "end_time": start + 5400, "state": 5], // awake
                ["start_time": start + 5400, "end_time": start + 7200, "state": 4], // rem
            ],
        ]
        let sessions = MiParser.sleepSessions([item(time: start, value: value, sid: "user1")])
        XCTAssertEqual(sessions.count, 1)
        let session = sessions[0]
        XCTAssertEqual(session.durationMinutes, 360)
        XCTAssertEqual(session.sleepScore, 90)
        XCTAssertEqual(session.segments.count, 3)
        XCTAssertEqual(session.segments[0].stage, .deep)
        XCTAssertEqual(session.segments[1].stage, .awake)
        XCTAssertEqual(session.segments[2].stage, .rem)
        XCTAssertEqual(session.stageSummary[.deep], 60)
        XCTAssertEqual(session.stageSummary[.awake], 30)
        XCTAssertEqual(session.stageSummary[.rem], 30)
    }

    func testMixedSleepItemsPreserveValidShortStagesAndTheirIDs() throws {
        let t = 1_782_000_000
        let deep = ["start_time": t, "end_time": t + 12, "state": 2]
        let rem = ["start_time": t + 15, "end_time": t + 32, "state": 4]
        func parse(_ items: [Any]) throws -> MiSleepSession {
            let payload: [String: Any] = ["bedtime": t, "wake_up_time": t + 60, "items": items]
            return try XCTUnwrap(MiParser.sleepSessions([item(time: t, value: payload, sid: "fixture")]).first)
        }
        let clean = try parse([deep, rem])
        let mixed = try parse([NSNull(), deep, "bad", ["end_time": t], rem])
        XCTAssertEqual(mixed.segments, clean.segments)
        XCTAssertEqual(mixed.segments.map(\.stage), [.deep, .rem])
        XCTAssertEqual(mixed.sleepId, clean.sleepId)
        XCTAssertEqual(TypeMapper.sleepSamples(mixed).count, 3)
        XCTAssertTrue(try parse([NSNull()]).segments.isEmpty)
    }

    func testZeroPrimarySleepTimestampsUseDeviceBounds() throws {
        let t = 1_782_000_000
        let row = item(time: t, value: ["bedtime": 0, "device_bedtime": t,
                                        "wake_up_time": "0", "device_wake_up_time": t + 60,
                                        "avg_hrv": 41, "avg_breath": 13,
                                        "items": [["start_time": t, "end_time": t + 60, "state": 2]]] as [String: Any])
        let session = try XCTUnwrap(MiSleepSession.reconciled(MiParser.sleepSessions([row])).first)
        XCTAssertEqual(session.startAt, Date(timeIntervalSince1970: Double(t)))
        XCTAssertEqual(session.endAt, Date(timeIntervalSince1970: Double(t + 60)))
        XCTAssertEqual(TypeMapper.sleepSamples(session).count, 2)
        XCTAssertEqual(MiParser.hrvSamples([row]).first?.startAt, session.startAt)
        XCTAssertEqual(MiParser.respiratoryRateSamples([row]).first?.endAt, session.endAt)
    }

    func testWorkoutsParsing() {
        let start = 1_782_000_000
        let value = #"{"start_time": 1782000000, "end_time": 1782003600, "duration": 3600, "distance": 10000, "calories": 500, "avg_hrm": 140, "max_hrm": 175}"#
        let workouts = MiParser.workouts([item(time: start, value: value, sid: "user1", key: "running")])
        XCTAssertEqual(workouts.count, 1)
        let workout = workouts[0]
        XCTAssertEqual(workout.activityType, "running")
        XCTAssertEqual(workout.durationMinutes, 60)
        XCTAssertEqual(workout.distanceM, 10000)
        XCTAssertEqual(workout.caloriesKcal, 500)
        XCTAssertEqual(workout.avgHeartRateBpm, 140)
        XCTAssertEqual(workout.maxHeartRateBpm, 175)
    }

    func testHRVParsing() {
        let start = 1_782_000_000
        let value: [String: Any] = [
            "avg_hrv": 37,
            "bedtime": start,
            "wake_up_time": start + 6 * 3600,
        ]
        let samples = MiParser.hrvSamples([item(time: start, value: value, sid: "user1")])
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples[0].sdnnMs, 37)
        XCTAssertEqual(samples[0].id, "mi_fitness_hrv_user1_\(start)")
    }

    func testRespiratoryRateParsing() {
        let start = 1_782_000_000
        let value: [String: Any] = [
            "avg_breath": 16,
            "bedtime": start,
            "wake_up_time": start + 6 * 3600,
        ]
        let samples = MiParser.respiratoryRateSamples([item(time: start, value: value, sid: "user1")])
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples[0].breathsPerMinute, 16)
        XCTAssertEqual(samples[0].id, "mi_fitness_respiratory_user1_\(start)")
    }

    func testHeartRateParsing() {
        let ts = 1_782_000_000
        let passive = item(time: ts, value: ["bpm": 72, "type": 0])
        let active = item(time: ts + 60, value: ["bpm": 130, "type": 1])
        let resting = item(time: ts + 120, value: ["bpm": 55])
        let samples = MiParser.heartRateSamples([passive, active], restingItems: [resting])
        XCTAssertEqual(samples.count, 3)
        XCTAssertEqual(samples[0].sampleType, .passive)
        XCTAssertEqual(samples[1].sampleType, .active)
        XCTAssertEqual(samples[2].sampleType, .resting)
        XCTAssertEqual(samples[2].bpm, 55)
    }
}
