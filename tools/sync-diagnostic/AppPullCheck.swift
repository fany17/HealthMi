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
        let loginCounts = RequestMetrics()
        let grant = try await MiSessionClient.login(userId: "fixture-user", passToken: "fixture-middle",
                                                    metrics: loginCounts, protocols: [FixtureProtocol.self])
        try check(grant.cookies == FixtureProtocol.PullCase.empty.cookie && grant.ssecurity == Array(FixtureProtocol.secret)
                  && loginCounts.snapshot.requests == 3, "App 冷启动接受未轮换账号 Token 的成功响应，保留中间回调发放的服务 Cookie")
        let headerGrant = try await MiSessionClient.login(userId: "fixture-user", passToken: "fixture-header-key",
                                                         protocols: [FixtureProtocol.self])
        try check(headerGrant.ssecurity == Array(FixtureProtocol.secret) && headerGrant.cookies == FixtureProtocol.PullCase.empty.cookie,
                  "App 接受小米受信任回调签发的服务密钥")
        for input in ["fixture-external", "fixture-bad-hop"] {
            do {
                _ = try await MiSessionClient.login(userId: "fixture-user", passToken: input, protocols: [FixtureProtocol.self])
                throw FailedCheck(description: "接受了外部回调地址")
            } catch MiLoginError.badPayload { try check(true, "App 拒绝未授权的服务回调 · " + input) }
        }
        do {
            _ = try await MiSessionClient.login(userId: "fixture-user", passToken: "fixture-http", protocols: [FixtureProtocol.self])
            throw FailedCheck(description: "认证服务暂时失败误报成功")
        } catch let error as MiAPIError {
            try check(!error.isAuthError && error.isRetriable, "登录服务临时故障可延后重试，不误报账号过期")
        }
        try check(month.startTime == FixtureProtocol.firstSecond && month.endTime == FixtureProtocol.afterLastDay - 1,
                  "App 30 天选择包含首尾日期")

        for scenario: FixtureProtocol.PullCase in [.records, .empty] {
            let api = MiAPIClient(fixtureSession: transport, fixtureCookie: scenario.cookie)
            let rows = try await api.fetchData(key: "sleep", startTime: month.startTime, endTime: month.endTime)
            let counts = await api.requestCounts()
            let expected = scenario == .records ? 4 : 0
            try check(rows.count == expected && counts.pages == 2, "App 正常分页 · \(scenario.rawValue) · \(expected) 条")
        }

        for scenario: FixtureProtocol.PullCase in [.missingList, .malformedList, .invalidMore, .failedSecondPage, .malformedRow, .invalidRowTime] {
            let api = MiAPIClient(fixtureSession: transport, fixtureCookie: scenario.cookie)
            do {
                _ = try await api.fetchData(key: "sleep", startTime: month.startTime, endTime: month.endTime)
                throw FailedCheck(description: "异常页被当作成功：" + scenario.rawValue)
            } catch MiAPIError.invalidResponse {
                let counts = await api.requestCounts()
                let late = scenario == .failedSecondPage
                try check(counts.requests == (late ? 2 : 1) && counts.pages == (late ? 1 : 0)
                          && counts.rawRows == (late ? 2 : 0), "App 拒绝异常响应并只统计已解析页 · " + scenario.rawValue)
            }
        }
        let sports = MiAPIClient(fixtureSession: transport, fixtureCookie: FixtureProtocol.PullCase.records.cookie)
        try check(try await sports.fetchSportRecords(startTime: month.startTime, endTime: month.endTime).count == 4,
                  "运动接口正确解析 sport_records 的多页结果")
        let badSport = MiAPIClient(fixtureSession: transport, fixtureCookie: FixtureProtocol.PullCase.malformedList.cookie)
        do {
            _ = try await badSport.fetchSportRecords(startTime: month.startTime, endTime: month.endTime)
            throw FailedCheck(description: "运动列表格式异常仍成功")
        } catch MiAPIError.invalidResponse { try check(true, "运动接口同样拒绝异常列表") }

        let dense = MiAPIClient(fixtureSession: transport, fixtureCookie: FixtureProtocol.PullCase.denseMonth.cookie)
        await dense.beginRun(background: false)
        let pieces = try await dense.fetchData(key: "heart_rate", startTime: month.startTime, endTime: month.endTime)
        let densityCounts = await dense.requestCounts()
        try check(pieces.count == 4 && Set(pieces.compactMap(\.time)).count == 4 && densityCounts.pages > 200,
                  "首次普通前台增量触及 200 页后分段，包含首尾且不重复")
        await dense.beginRun(background: true)
        do {
            _ = try await dense.fetchData(key: "heart_rate", startTime: month.startTime, endTime: month.endTime)
            throw FailedCheck(description: "后台不应尝试大范围拆分")
        } catch MiAPIError.paginationLimit {
            let counts = await dense.requestCounts()
            try check(counts.requests == 200, "后台保留分页上限且不继续扩大请求")
        }
        let padded = MiAPIClient(fixtureSession: transport, fixtureCookie: FixtureProtocol.PullCase.denseSleepDays.cookie)
        await padded.beginRun(background: false, incremental: false)
        let firstCloudDay = FixtureProtocol.targetDay - 86400
        let paddedRows = try await padded.fetchData(key: "sleep", startTime: firstCloudDay, endTime: month.endTime,
                                                   paddedSingleDay: true)
        let paddedCounts = await padded.requestCounts()
        try check(paddedRows.compactMap(\.time).sorted() == [FixtureProtocol.targetDay + 3600, month.endTime] &&
                  paddedCounts.pages == 203, "一个起床日的邻日查询超限时各查三个云端日，不漏不重")
        await padded.beginRun(background: true)
        do {
            _ = try await padded.fetchData(key: "sleep", startTime: firstCloudDay, endTime: month.endTime, paddedSingleDay: true)
            throw FailedCheck(description: "后台不应额外拆分邻日查询")
        } catch MiAPIError.paginationLimit {
            let counts = await padded.requestCounts()
            try check(counts.requests == 200, "后台睡眠查询保留 200 页上限")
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
            throw FailedCheck(description: "异常空响应提交了完成记录")
        } catch let failure as BackfillFailure {
            guard case MiAPIError.invalidResponse = failure.underlying else { throw failure }
            let reopened = try BackfillProgressStore(url: checkpoint)
            try check(reopened.pending(scope: "fixture", type: .sleep, range: month, now: now) == [month],
                      "App 拒绝异常页后保留整段待回填")
        }
        let validEmpty = MiAPIClient(fixtureSession: transport, fixtureCookie: FixtureProtocol.PullCase.empty.cookie)
        try await BackfillRunner.run(range: month, type: .sleep, scope: "ok", store: store, now: now) { part in
            _ = try await validEmpty.fetchData(key: "sleep", startTime: part.startTime, endTime: part.endTime)
        } completed: { _ in }
        let good = try BackfillProgressStore(url: checkpoint)
        try check(good.pending(scope: "ok", type: .sleep, range: month, now: now) ==
                  [SyncDateRange.recent(days: 2, timeZone: month.timeZone, now: now)],
                  "真正成功的空页可续跑，昨天和今天继续回看")
        try check(good.pending(scope: "fixture", type: .sleep, range: month, now: now) == [month],
                  "成功分段与失败范围独立")

    }

    private static func check(_ condition: Bool, _ description: String) throws {
        guard condition else { throw FailedCheck(description: description) }
        print("✓ " + description)
    }
}
