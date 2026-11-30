import SwiftData
import XCTest
@testable import HealthMi

@MainActor
final class SyncStateStoreTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([SyncState.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [config])
    }

    func testRecordUpdatesState() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let type: SyncDataType = .heartRate
        let highWater = Date()
        try SyncStateStore.record(type: type, highWater: highWater, added: 42, in: context)

        let state = SyncStateStore.state(for: type, in: context)
        XCTAssertNotNil(state)
        XCTAssertEqual(state?.lastSyncedEnd?.timeIntervalSince(highWater) ?? -1, 0, accuracy: 1)
        XCTAssertEqual(state?.lastAddedCount, 42)
    }

    func testClearAllRemovesAllStates() throws {
        let container = try makeContainer()
        let context = container.mainContext
        try SyncStateStore.record(type: .heartRate, highWater: Date(), added: 10, in: context)
        try SyncStateStore.record(type: .sleep, highWater: Date(), added: 5, in: context)
        try SyncStateStore.record(type: .spo2, highWater: Date(), added: 3, in: context)

        SyncStateStore.clearAll(in: context)

        for type in SyncDataType.allCases {
            XCTAssertNil(SyncStateStore.state(for: type, in: context))
        }
    }

    func testRecordTwiceUpdatesSameRow() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let type: SyncDataType = .heartRate
        try SyncStateStore.record(type: type, highWater: Date(timeIntervalSinceNow: -3600), added: 10, in: context)
        try SyncStateStore.record(type: type, highWater: Date(), added: 20, in: context)

        let state = SyncStateStore.state(for: type, in: context)
        XCTAssertEqual(state?.lastAddedCount, 20)
    }

    func testStressBackfillPreservesOutsideHistoryAndDeduplicatesInput() throws {
        let schema = Schema([StressRecord.self])
        let container = try ModelContainer(for: schema, configurations: [
            ModelConfiguration(schema: schema, isStoredInMemoryOnly: true),
        ])
        let context = ModelContext(container)
        let before = MiStressSample(timestamp: Date(timeIntervalSince1970: 99), stressScore: 10)
        let inside = MiStressSample(timestamp: Date(timeIntervalSince1970: 100), stressScore: 20)
        let after = MiStressSample(timestamp: Date(timeIntervalSince1970: 201), stressScore: 30)
        for sample in [before, inside, after] {
            context.insert(StressRecord(externalID: sample.id, timestamp: sample.timestamp, stressScore: sample.stressScore))
        }
        try context.save()
        let updated = MiStressSample(timestamp: inside.timestamp, stressScore: 40)
        let added = try StressStore.replace(
            samples: [updated, updated],
            range: Date(timeIntervalSince1970: 100)...Date(timeIntervalSince1970: 200), in: context
        )
        // Read with another context to check committed data rather than cached objects.
        let records = try ModelContext(container).fetch(FetchDescriptor<StressRecord>())
        XCTAssertEqual(added, 1)
        XCTAssertEqual(records.count, 3)
        XCTAssertEqual(records.first { $0.externalID == inside.id }?.stressScore, 40)
        XCTAssertEqual(records.first { $0.externalID == before.id }?.stressScore, 10)
        XCTAssertEqual(records.first { $0.externalID == after.id }?.stressScore, 30)
    }

    func testEmptyStressBackfillPreservesHistory() throws {
        let schema = Schema([StressRecord.self])
        let container = try ModelContainer(for: schema, configurations: [
            ModelConfiguration(schema: schema, isStoredInMemoryOnly: true),
        ])
        let context = ModelContext(container)
        for seconds in [99, 100, 200, 201] {
            context.insert(StressRecord(externalID: "test_\(seconds)", timestamp: Date(timeIntervalSince1970: Double(seconds)), stressScore: 10))
        }
        try context.save()
        let added = try StressStore.replace(
            samples: [], range: Date(timeIntervalSince1970: 100)...Date(timeIntervalSince1970: 200), in: context
        )
        let records = try ModelContext(container).fetch(FetchDescriptor<StressRecord>())
        XCTAssertEqual(added, 0)
        XCTAssertEqual(Set(records.map(\.externalID)), ["test_99", "test_100", "test_200", "test_201"])
    }
    func testIncrementalCursorCannotMoveBackward() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let newer = Date(timeIntervalSince1970: 200)
        try SyncStateStore.record(type: .sleep, highWater: newer, added: 1, in: context)
        try SyncStateStore.record(type: .sleep, highWater: Date(timeIntervalSince1970: 100), added: 1, in: context)
        XCTAssertEqual(SyncStateStore.state(for: .sleep, in: context)?.lastSyncedEnd, newer)
    }

    func testRepeatedStressBackfillKeepsCountAndOutsideSamples() throws {
        let schema = Schema([StressRecord.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = container.mainContext
        let inside = MiStressSample(timestamp: Date(timeIntervalSince1970: 100), stressScore: 25)
        let outside = MiStressSample(timestamp: Date(timeIntervalSince1970: 201), stressScore: 50)
        _ = try StressStore.save(samples: [inside, outside, outside], in: context)
        for _ in 0..<2 {
            _ = try StressStore.replace(samples: [inside, inside], range: inside.timestamp...Date(timeIntervalSince1970: 200), in: context)
        }
        let records = try ModelContext(container).fetch(FetchDescriptor<StressRecord>())
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(Set(records.map(\.externalID)), [inside.id, outside.id])
    }

}
