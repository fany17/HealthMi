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
        try await checkSleepReports(transport: transport, month: month, now: now, store: store)
    }

    private static func checkSleepReports(transport: URLSession, month: SyncDateRange, now: Date,
                                          store: BackfillProgressStore) async throws {
        let api = MiAPIClient(fixtureSession: transport, fixtureCookie: FixtureProtocol.PullCase.sleepReports.cookie)
        let reports = try await api.fetchSleepDailyReports(in: month)
        let counts = await api.requestCounts()
        try check(reports.count == 2 && counts.pages == 2 && counts.rawRows == 0,
                  "睡眠日报用秒级 UTC 日期边界、daily_report 标签和 next_key 读取全部页")
        let dstDate = ISO8601DateFormatter().date(from: "2025-11-02T20:00:00Z")!
        let dst = try SyncDateRange(start: dstDate, end: dstDate,
                                   timeZone: TimeZone(identifier: "America/Los_Angeles")!, now: now)
        let reportBounds = SleepPull.reportWindow(for: dst)
        try check(dst.endTime - dst.startTime + 1 == 25 * 3600 && reportBounds.end - reportBounds.start == 86400 &&
                  reportBounds.end == Int(ISO8601DateFormatter().date(from: "2025-11-02T00:00:00Z")!.timeIntervalSince1970),
                  "夏令时 25 小时的本地日期仍使用正确的 UTC 日报日期")
        let bad = MiAPIClient(fixtureSession: transport, fixtureCookie: FixtureProtocol.PullCase.failedReportPage.cookie)
        do {
            _ = try await bad.fetchSleepDailyReports(in: month)
            throw FailedCheck(description: "日报第二页失败仍成功")
        } catch MiAPIError.invalidResponse { try check(true, "日报后续页异常不得当成完整结果") }

        func row(_ time: Int, _ value: [String: Any]) throws -> MiItem {
            MiItem(time: time, zoneOffset: 28800, zoneName: "Asia/Shanghai", sid: "fixture-sensor", key: "sleep",
                   category: nil, valueData: try JSONSerialization.data(withJSONObject: value))
        }
        let days = [FixtureProtocol.firstSecond, FixtureProtocol.targetDay]
        let complete = try days.map { day in
            try row(day + 3600, ["bedtime": day + 1800, "wake_up_time": day + 3600,
                "items": [["start_time": day + 1800, "end_time": day + 3600, "state": 2]]])
        }
        try SleepPull.validateReports(reports, against: complete, in: month)
        try check(true, "日报与完整原始分期一致时通过，不重复施加时区偏移")
        func reject(_ reports: [MiItem], _ items: [MiItem], _ title: String) throws {
            do {
                try SleepPull.validateReports(reports, against: items, in: month)
                throw FailedCheck(description: title)
            } catch MiAPIError.invalidResponse { try check(true, title) }
        }
        try reject(reports, [], "日报证明有睡眠时，原始空列表不再视为成功")
        try reject(reports, [complete[0]], "其他日期有完整睡眠也不能掩盖缺失日")
        let day = FixtureProtocol.targetDay
        let summary = try row(day + 3600, ["bedtime": day + 1800, "wake_up_time": day + 3600, "items": []])
        try reject(reports, [complete[0], summary], "仅有卧床概要不能满足日报中的详细分期")
        let partial = try row(day + 3600, ["bedtime": day + 1800, "wake_up_time": day + 3600,
            "items": [["start_time": day + 1800, "end_time": day + 2700, "state": 2]]])
        try reject(reports, [complete[0], partial, partial], "重复的半段分期不能相加伪装成完整分期")
        let napReport = try row(day + 8 * 3600, ["total_duration": 30, "segment_details": [[
            "bedtime": day + 1800, "wake_up_time": day + 3600, "timezone": 32,
            "sleep_deep_duration": 0, "sleep_light_duration": 0, "sleep_rem_duration": 0]]])
        try SleepPull.validateReports([napReport], against: [summary], in: month)
        try check(true, "真实无分期小睡且有对应原始会话时允许完成")
        let unknownReport = try row(day + 8 * 3600, ["total_duration": 30])
        try reject([unknownReport], complete, "日报缺少会话范围时不能凭总时长猜测分期完整")
        let oneDay = try SyncDateRange(start: month.start, end: month.start, timeZone: month.timeZone, now: now)
        try SleepPull.validateReports(reports, against: [complete[0]], in: oneDay)
        try check(true, "选择单日时忽略其他日期的日报，不误报范围外缺失")
        try SleepPull.validateReports([], against: [], in: month)
        try check(true, "两个接口均为空时不凭空宣称缺少睡眠")

        do {
            try await BackfillRunner.run(range: month, type: .sleep, scope: "reports", store: store, now: now) { part in
                try SleepPull.validateReports(reports, against: [], in: part)
            } completed: { _ in }
            throw FailedCheck(description: "已知缺失仍保存了完成进度")
        } catch let error as BackfillFailure {
            guard case MiAPIError.invalidResponse = error.underlying else { throw error }
            try check(store.pending(scope: "reports", type: .sleep, range: month, now: now) == [month],
                      "日报确认缺失后整段保持待重试，不能写入成功进度")
        }
        let legacyURL = FileManager.default.temporaryDirectory.appendingPathComponent("report-migration-\(UUID())/progress.json")
        defer { try? FileManager.default.removeItem(at: legacyURL.deletingLastPathComponent()) }
        let legacy = try BackfillProgressStore(url: legacyURL)
        for type in [SyncDataType.sleep, .heartRate] {
            try legacy.record(scope: "fixture", type: type, range: oneDay, now: now)
        }
        var document = try JSONSerialization.jsonObject(with: Data(contentsOf: legacyURL)) as! [String: Any]
        document["version"] = 5
        try JSONSerialization.data(withJSONObject: document).write(to: legacyURL)
        let migrated = try BackfillProgressStore(url: legacyURL)
        try check(migrated.pending(scope: "fixture", type: .sleep, range: oneDay, now: now) == [oneDay] &&
                  migrated.pending(scope: "fixture", type: .heartRate, range: oneDay, now: now).isEmpty,
                  "旧版未核对日报的睡眠完成记录重开，心率进度保留")
    }

    private static func check(_ condition: Bool, _ description: String) throws {
        guard condition else { throw FailedCheck(description: description) }
        print("✓ " + description)
    }
}
