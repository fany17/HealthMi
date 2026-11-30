import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

struct CheckError: Error, CustomStringConvertible { let description: String }
func verify(_ ok: Bool, _ message: String) throws {
    if !ok { throw CheckError(description: message) }
    print("✓ " + message)
}

enum Checks {
    static func run() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day = try DayWindow(date: "2025-11-02", region: .us, now: now)
        try verify(day.end.timeIntervalSince(day.start) == 25 * 3600, "所选区域的夏令时边界")
        let today = try DayWindow(date: "2025-11-02", region: .us, now: day.start)
        try verify(today.sleepEnd == day.end, "目标为今天时不查询下一个日历日")
        try verify((try? DayWindow(date: "2025-02-30", region: .cn, now: now)) == nil &&
                   (try? DayWindow(date: "2030-01-01", region: .cn, now: now)) == nil, "无效日期和未来日期")
        let month = try DayWindow(date: "2026-11-30", region: .cn,
                                  now: Date(timeIntervalSince1970: 1_796_040_000), startDate: "2026-11-01")
        try verify(month.end.timeIntervalSince(month.start) == 30 * 86400 &&
                   month.sleepStart == month.start && month.sleepEnd == month.end &&
                   (try? DayWindow(date: "2026-11-30", region: .cn,
                                   now: Date(timeIntervalSince1970: 1_796_040_000), startDate: "2026-12-01")) == nil,
                   "30 天范围包含首尾两天，心率与睡眠使用相同日期边界")
        let t = Int(day.start.timeIntervalSince1970)
        func raw(_ value: [String: Any], at: Int = 0) -> MiItem {
            Wire.makeItem(["sid": "fixture-not-an-account", "time": at, "value": value])
        }
        func session(_ stages: [[String: Int]]) -> MiItem {
            raw(["bedtime": t - 3600, "wake_up_time": t + 7200, "items": stages], at: t + 7200)
        }
        let stages = [
            ["start_time": t - 3600, "end_time": t + 300, "state": 2],
            ["start_time": t + 300, "end_time": t + 329, "state": 4],
            ["start_time": t + 329, "end_time": t + 359, "state": 5],
            ["start_time": t + 400, "end_time": t + 390, "state": 3]]
        let sleep = SleepReport([session(stages)], day: day)
        func episode(_ a: Int, _ b: Int, state: Int) -> MiItem {
            raw(["bedtime": t + a, "wake_up_time": t + b, "items": [
                ["start_time": t + a, "end_time": t + b, "state": state]]], at: t)
        }
        let prior = episode(-32400, -3600, state: 2)
        let night = episode(-900, 1800, state: 4)
        let nap = episode(43200, 45000, state: 3)
        for rows in [[prior, night], [night, prior], [night, prior, night]] {
            let report = SleepReport(rows, day: day)
            try verify(report.mappedBeds == 1 && report.uniqueStages == 1 && report.collidingKeys == 1,
                       "同键跨起床日的独立会话仍映射目标卧床和分期")
        }
        let two = MiSleepSession.waking(MiParser.sleepSessions([night, nap, night]), in: day.start...day.end.addingTimeInterval(-1))
        let mapped = two.flatMap(TypeMapper.sleepSamples)
        try verify(two.count == 2 && Set(mapped.map(\.id)).count == 4 && SleepReport([night, nap], day: day).uniqueStages == 2,
                   "同日午睡和夜睡各有独立卧床及分期标识")
        try verify(sleep.rawStages == 4 && sleep.parsedStages == 3 && sleep.shortStages == 1 &&
                   sleep.mappedStages == 3 && sleep.uniqueStages == 3, "真实解析和映射区分非法片段、29 秒和 30 秒")
        try verify(sleep.crossMidnight == 1 && sleep.wakeDay == 1 && sleep.asleepStartingEarlier == 1 &&
                   sleep.asleepStartingOnDay == 1, "跨午夜会话与按开始日展示")
        let mixed: [Any] = [stages[0], NSNull(), "bad", stages[1], stages[2], stages[3]]
        let mixedReport = SleepReport([raw(["bedtime": 0, "device_bedtime": t - 3600, "wake_up_time": 0,
                                           "device_wake_up_time": t + 7200, "items": mixed], at: t + 7200)], day: day)
        try verify(mixedReport.wakeDay == 1 && mixedReport.rawStages == 6 && mixedReport.wrongList == 1 &&
                   mixedReport.parsedStages == 3 && mixedReport.expected == sleep.expected,
                   "主时间为零且分期列表夹有空值时，保留设备时间与每个有效分期")
        let duplicate = SleepReport([session(stages), session([["start_time": t - 3600, "end_time": t + 400, "state": 2]])], day: day)
        try verify(duplicate.stageIDRevisions == 1 && duplicate.uniqueStages == 1, "完整修订覆盖较早快照时不混写相互冲突的分期")
        let repeatedID = SleepReport([session([stages[0], ["start_time": t - 3600, "end_time": t + 500, "state": 2]])], day: day)
        try verify(repeatedID.mappedStages == 2 && repeatedID.uniqueStages == 1 &&
                   repeatedID.expected.values.first == Date(timeIntervalSince1970: Double(t + 300)),
                   "同一批内重复分期标识与手机一致，保留首条结束时间")
        let summary = SleepReport([raw(["bedtime": t, "wake_up_time": t + 60], at: t + 60), raw([:], at: t),
                                   raw(["bedtime": t - 7200, "wake_up_time": t - 4000], at: t - 4000)], day: day)
        try verify(summary.onlyInBed == 1 && summary.missingList == 1 && summary.unparsed == 1 && summary.otherDays == 1,
                   "概要、无法解析和仅相邻日分开计数")
        try verify(summary.finding.contains("卧床") && SleepReport([], day: day).finding.contains("零条"),
                   "摘要区分仅卧床和云端零条")
        let pulse = PulseReport([raw(["bpm": 60], at: t), raw(["bpm": 61], at: t), raw(["bpm": 0], at: t+1),
                                 raw(["items": []], at: t+5), raw(["bpm": 65], at: t-1)], resting: false, day: day)
        try verify(pulse.rows == 5 && pulse.mapped == 3 && pulse.outside == 1 && pulse.unique == 2 &&
                   pulse.different == 1 && pulse.nestedWithoutBPM == 1, "同秒不同心率、区域日期范围和不匹配的数据结构")
        try verify(pulse.finding.contains("保留"), "摘要指出确实发生的同秒去重")
        let resting = PulseReport([raw(["bpm": 55, "date_time": t], at: t-1)], resting: true, day: day)
        let original = raw(["bpm": 66, "type": 0], at: t)
        let identical = raw(["type": 0, "bpm": 66], at: t)
        let different = raw(["type": 0, "bpm": 67], at: t)
        let comparison = WindowComparison(wide: [original, original], narrow: [identical, different, raw([:])],
                                          window: day.start..<day.end)
        try verify(comparison.wideInWindow == comparison.narrowInWindow && comparison.onlyWide == 1 &&
                   comparison.onlyNarrow == 1 && comparison.narrowWithoutTime == 1,
                   "同日两侧条数相等时仍能区分不同内容、重复次数及无法归日的条目")
        try verify(resting.unique == 1 && Set(resting.expected.keys).isDisjoint(with: pulse.expected.keys), "静息心率独立类型和时间字段")
        let empty = try PageDecoder.decode(["code": 0, "result": ["data_list": []]])
        let encoded = try PageDecoder.decode(["code": 0, "result": ["data_list": [["time": t, "value": "{\"bpm\":61}"]]]])
        try verify(encoded.items.count == 1 && encoded.items[0].valueData.flatMap(MiJSON.object)?["bpm"] as? Int == 61,
                   "兼容 value 采用 JSON 字符串编码的真实接口格式")
        try verify(empty.items.isEmpty && !empty.hasMore, "明确的空响应")
        try verify(Wire.dataString(startTime: 1, endTime: 2, key: "sleep", nextKey: "next") ==
                   "{\"start_time\":1,\"end_time\":2,\"key\":\"sleep\",\"next_key\":\"next\"}",
                   "直接复用手机端的查询参数编码")
        for result: [String: Any] in [[:], ["data_list": 0], ["data_list": [], "has_more": "bad"],
                                      ["data_list": [], "next_key": "next"], ["data_list": [["time": "NaN"]]]] {
            guard (try? PageDecoder.decode(["code": 0, "result": result])) == nil else { throw CheckError(description: "异常响应变成成功") }
        }
        try verify(true, "缺字段、错误分页类型、危险数值不会报零条成功")
        do {
            _ = try await MiPagination.fetch(delayNanoseconds: 0) { _ in MiPage(items: [], hasMore: true, nextKey: "repeat") }
            throw CheckError(description: "未终止循环")
        } catch MiAPIError.cursorLoop { try verify(true, "分页游标循环保护") }
        do {
            _ = try await MiPagination.fetch(delayNanoseconds: 0) { cursor in
                MiPage(items: [], hasMore: true, nextKey: String((Int(cursor ?? "0") ?? 0) + 1))
            }
            throw CheckError(description: "超过 200 页仍继续")
        } catch MiAPIError.paginationLimit { try verify(true, "继承 App 的 200 页上限，不输出部分数据为完整结果") }
        do {
            _ = try await MiPagination.fetch(delayNanoseconds: 0) { _ in MiPage(items: [], hasMore: true, nextKey: nil) }
            throw CheckError(description: "漏游标仍成功")
        } catch MiAPIError.invalidResponse { try verify(true, "有后续但无游标时终止") }
        try verify(ServiceURL.trusted(URL(string: "https://account.xiaomi.com/a")) &&
                   !["http://account.xiaomi.com", "https://xiaomi.com.invalid", "https://user@mi.com", "https://mi.com:444"]
                    .contains { ServiceURL.trusted(URL(string: $0)) }, "HTTPS、域名边界和重定向目的地限制")
        try verify(["about:blank", "about:srcdoc", "https://account.xiaomi.com/pass/serviceLogin"]
                    .allSatisfy { ServiceURL.loginNavigationAllowed(URL(string: $0)) } &&
                   ["about:config", "file:///tmp/private", "https://outside.invalid", "http://account.xiaomi.com"]
                    .allSatisfy { !ServiceURL.loginNavigationAllowed(URL(string: $0)) } &&
                   !ServiceURL.trusted(URL(string: "about:blank")),
                   "小米登录内部空白页面可加载，服务凭据仍仅发送至小米 HTTPS 接口")
        let id = pulse.expected.keys.sorted().first!
        let fixture = """
        <HealthData>
        <Record type="HKQuantityTypeIdentifierHeartRate" sourceName="Other" endDate="2025-11-02 00:02:00 -0700">
        <MetadataEntry key="HKExternalUUID" value="\(id)"/></Record>
        <Record type="HKQuantityTypeIdentifierHeartRate" sourceName="HealthMi" endDate="2025-11-02 00:00:00 -0700">
        <MetadataEntry key="HKExternalUUID" value="\(id)"/></Record></HealthData>
        """
        let lines = try ExportComparison(expected: [.pulse: pulse.expected]).read(XMLParser(data: Data(fixture.utf8)))
        try verify(lines.contains { $0.contains("匹配 1，结束时间不同 0") } && !lines.joined().contains(id),
                   "自选本地 XML 只比较 HealthMi 来源，输出不含个人标识")
        let wrong = ExportComparison(expected: [:])
        try verify((try? wrong.read(XMLParser(data: Data("<Other/>".utf8)))) == nil, "无效导出不会报未写入")
        try verify(!(sleep.lines + pulse.lines).joined().contains("fixture-not-an-account"), "可分享摘要不含设备或记录标识")
    }
}

#if CORE_CHECK
@main enum CoreCheck {
    static func main() async throws { try await Checks.run() }
}
#endif
