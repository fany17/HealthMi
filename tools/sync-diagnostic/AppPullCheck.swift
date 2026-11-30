import Foundation

@main @MainActor
enum AppPullCheck {
    private struct FailedCheck: Error, CustomStringConvertible {
        let description: String
    }

    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]
        let transport = URLSession(configuration: config)
        defer { transport.invalidateAndCancel() }

        let now = Date(timeIntervalSince1970: Double(FixtureProtocol.afterLastDay - 1))
        let month = SyncDateRange.recent(days: 30, timeZone: MiRegion.cn.timeZone, now: now)
        try check(month.startTime == FixtureProtocol.firstSecond && month.endTime == FixtureProtocol.afterLastDay - 1,
                  "App 30 天选择包含首尾日期")

        for scenario: FixtureProtocol.PullCase in [.records, .empty] {
            let api = MiAPIClient(fixtureSession: transport, fixtureCookie: scenario.cookie)
            let rows = try await api.fetchData(key: "sleep", startTime: month.startTime, endTime: month.endTime)
            let counts = await api.requestCounts()
            let expected = scenario == .records ? 4 : 0
            try check(rows.count == expected && counts.pages == 2, "App 正常分页 · \(scenario.rawValue) · \(expected) 条")
        }

        let observations: [(FixtureProtocol.PullCase, Int, Int)] = [
            (.missingList, 0, 1), (.malformedList, 0, 1), (.invalidMore, 1, 1), (.failedSecondPage, 2, 2)
        ]
        for (scenario, legacyRows, legacyPages) in observations {
            let api = MiAPIClient(fixtureSession: transport, fixtureCookie: scenario.cookie)
            do {
                let rows = try await api.fetchData(key: "sleep", startTime: month.startTime, endTime: month.endTime)
                let counts = await api.requestCounts()
                guard rows.count == legacyRows, counts.pages == legacyPages else { throw FailedCheck(description: scenario.rawValue) }
                print("已知缺陷 · \(scenario.rawValue) · App 返回 \(rows.count) 条并结束（\(counts.pages) 页）")
            } catch MiAPIError.invalidResponse {
                print("✓ App 拒绝异常响应 · \(scenario.rawValue)")
            }
        }

        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let checkpoint = scratch.appendingPathComponent("fixture-progress.json")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = try BackfillProgressStore(url: checkpoint)
        let api = MiAPIClient(fixtureSession: transport, fixtureCookie: FixtureProtocol.PullCase.missingList.cookie)
        do {
            try await BackfillRunner.run(range: month, type: .sleep, scope: "fixture", store: store, now: now) { part in
                _ = try await api.fetchData(key: "sleep", startTime: part.startTime, endTime: part.endTime)
            } completed: { _ in }
            let reopened = try BackfillProgressStore(url: checkpoint)
            let recent = SyncDateRange.recent(days: 2, timeZone: month.timeZone, now: now)
            let remaining = reopened.pending(scope: "fixture", type: .sleep, range: month, now: now)
            guard remaining == [recent] else { throw FailedCheck(description: "异常空响应后的回填进度") }
            print("已知缺陷 · 缺失列表被记为完成，下一次回填只需查询最近两天")
        } catch let failure as BackfillFailure {
            guard case MiAPIError.invalidResponse = failure.underlying else { throw failure }
            let reopened = try BackfillProgressStore(url: checkpoint)
            try check(reopened.pending(scope: "fixture", type: .sleep, range: month, now: now) == [month],
                      "App 拒绝异常页后保留整段待回填")
        }
    }

    private static func check(_ condition: Bool, _ description: String) throws {
        guard condition else { throw FailedCheck(description: description) }
        print("✓ " + description)
    }
}
