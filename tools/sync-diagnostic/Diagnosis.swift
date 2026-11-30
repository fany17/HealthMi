import Foundation

// Lightweight output values for the unmodified iOS TypeMapper method bodies.
// No HKHealthStore, SwiftData, Keychain, or sync cursor exists in this tool.
enum HKCategoryValueSleepAnalysis { case inBed, awake, asleepCore, asleepDeep, asleepREM }
enum HKQuantityTypeIdentifier { case heartRate, restingHeartRate }
struct Units {
    static func count() -> Self { Self() }
    static func minute() -> Self { Self() }
    func unitDivided(by: Self) -> Self { self }
}
struct HKCategorySample {
    let value: HKCategoryValueSleepAnalysis
    let start: Date
    let end: Date
    let id: String
}
struct HKQuantitySample {
    let value: Double
    let id: String
}
enum TypeMapper {
    static func category(_ value: HKCategoryValueSleepAnalysis, start: Date, end: Date, uuid: String) -> HKCategorySample {
        HKCategorySample(value: value, start: start, end: end, id: uuid)
    }
    static func quantity(_ type: HKQuantityTypeIdentifier, unit: Units, value: Double,
                         start: Date, end: Date, uuid: String) -> HKQuantitySample {
        HKQuantitySample(value: value, id: uuid)
    }
}

enum MiAPIError: Error {
    case paginationLimit, cursorLoop, invalidResponse(String), auth, network, cancelled
    case http(Int), service(Int), missingList, invalidDate, untrustedDestination

    // No server text, URLs, tokens or response bodies in any diagnostic message.
    var label: String {
        switch self {
        case .paginationLimit: return "单次查询超过 200 页，结果不完整"
        case .cursorLoop: return "分页游标重复，结果不完整"
        case .invalidResponse: return "返回格式或分页标记异常，结果不完整"
        case .missingList: return "缺少有效的 result.data_list，不能判为零条"
        case .auth: return "小米运动健康服务会话未建立或已失效"
        case .network: return "网络或 TLS 请求未完成"
        case .cancelled: return "已取消"
        case .http(let code): return "HTTP \(code)"
        case .service(let code): return "小米服务状态码 \(code)"
        case .invalidDate: return "日期无效或晚于所选区域的今天"
        case .untrustedDestination: return "请求目的地不在允许的小米 HTTPS 域名内"
        }
    }
}

struct DayWindow {
    let start: Date
    let end: Date  // exclusive
    let sleepStart: Date
    let sleepEnd: Date  // exclusive; up to the following calendar day
    let timeZone: TimeZone

    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    var dayCount: Int { calendar.dateComponents([.day], from: start, to: end).day! }

    static func formatter(_ region: MiRegion) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = region.timeZone
        f.dateFormat = "yyyy-MM-dd"
        f.isLenient = false
        return f
    }

    init(date text: String, region: MiRegion, now: Date = Date(), startDate: String? = nil) throws {
        let f = Self.formatter(region)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = region.timeZone
        let firstText = startDate ?? text
        guard let day = f.date(from: text), f.string(from: day) == text, day <= now,
              let first = f.date(from: firstText), f.string(from: first) == firstText, first <= day,
              let end = cal.date(byAdding: .day, value: 1, to: day),
              let previous = cal.date(byAdding: .day, value: -1, to: first),
              let following = cal.date(byAdding: .day, value: 1, to: end),
              let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now))
        else { throw MiAPIError.invalidDate }
        self.start = first
        self.end = end
        self.sleepStart = startDate == nil ? previous : first
        self.sleepEnd = startDate == nil ? min(following, tomorrow) : end
        self.timeZone = region.timeZone
    }

    func contains(_ value: Date) -> Bool { value >= start && value < end }

    func bounds(for key: QueryKey) -> Range<Date> {
        key == .sleep ? sleepStart..<sleepEnd : start..<end
    }
}

enum QueryKey: String, CaseIterable {
    case sleep, pulse = "heart_rate", resting = "resting_heart_rate"
    var label: String {
        switch self { case .sleep: return "睡眠"; case .pulse: return "普通心率"; case .resting: return "静息心率" }
    }
}

struct WindowComparison {
    let wideInWindow: Int
    let wideWithoutTime: Int
    let narrowInWindow: Int
    let narrowTotal: Int

    init(wide: [MiItem], narrow: [MiItem], window: Range<Date>) {
        func inWindow(_ rows: [MiItem]) -> Int {
            rows.filter { item in
                guard let seconds = Self.timestamp(item) else { return false }
                return window.contains(Date(timeIntervalSince1970: Double(seconds)))
            }.count
        }
        wideInWindow = inWindow(wide)
        wideWithoutTime = wide.filter { Self.timestamp($0) == nil }.count
        narrowInWindow = inWindow(narrow)
        narrowTotal = narrow.count
    }

    private static func timestamp(_ item: MiItem) -> Int? {
        guard let time = item.time, time > 0, time < 100_000_000_000 else { return nil }
        return time
    }

    var line: String {
        "短范围对照 · 按云端条目时间筛选：长范围内 \(wideInWindow)，短范围内 \(narrowInWindow)，短范围实际返回 \(narrowTotal)，长范围无法按时间归类 \(wideWithoutTime)"
    }
}

enum ServiceURL {
    static func loginNavigationAllowed(_ url: URL?) -> Bool {
        guard let url else { return false }
        if ["about:blank", "about:srcdoc"].contains(url.absoluteString) { return true }
        return trusted(url)
    }

    static func trusted(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased()
        else { return false }
        return ["xiaomi.com", "mi.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

enum PageDecoder {
    static func decode(_ obj: [String: Any]) throws -> MiPage {
        guard let code = integer(obj["code"]) else { throw MiAPIError.invalidResponse("code") }
        guard code == 0 else { throw MiAPIError.service(code) }
        guard let result = obj["result"] as? [String: Any],
              let rows = result["data_list"] as? [[String: Any]] else { throw MiAPIError.missingList }
        // The service may omit has_more on a final page. Malformed values must
        // not silently turn an unfinished query into an empty success.
        let more: Bool
        switch result["has_more"] {
        case nil:
            guard (MiJSON.string(result["next_key"]) ?? "").isEmpty else { throw MiAPIError.invalidResponse("has_more") }
            more = false
        case let n as NSNumber where n == 0 || n == 1: more = n == 1
        case let s as String where ["0", "1", "false", "true"].contains(s): more = s == "1" || s == "true"
        default: throw MiAPIError.invalidResponse("has_more")
        }
        // MiJSON.int in the audited app can trap on non-finite numeric strings.
        // Validate the small set of numeric inputs used by these two parsers
        // before passing an untrusted response to the real method bodies.
        let items = try rows.map { row -> MiItem in
            for key in ["time", "zone_offset"] { try checkNumber(row[key]) }
            let item = Wire.makeItem(row)
            if let value = item.valueData.flatMap(MiJSON.object) {
                for key in ["bedtime", "device_bedtime", "bed_timestamp", "wake_up_time", "device_wake_up_time",
                            "out_bed_timestamp", "duration", "awake_duration", "sleep_awake_duration", "score",
                            "sleep_score", "bpm", "type", "date_time"] { try checkNumber(value[key]) }
                for stage in value["items"] as? [[String: Any]] ?? [] {
                    for key in ["start_time", "end_time", "state"] { try checkNumber(stage[key]) }
                }
            }
            return item
        }
        return MiPage(items: items, hasMore: more, nextKey: MiJSON.string(result["next_key"]))
    }

    private static func integer(_ value: Any?) -> Int? {
        if let s = value as? String { return Int(s) }
        if let n = value as? NSNumber { return Int(n.stringValue) }
        return nil
    }

    private static func checkNumber(_ value: Any?) throws {
        let n: Double?
        if let s = value as? String { n = Double(s) }
        else { n = (value as? NSNumber)?.doubleValue }
        if let n, !n.isFinite || abs(n) > 1e15 { throw MiAPIError.invalidResponse("number") }
    }
}

struct SleepReport {
    var rows = 0, unparsed = 0, badIntervals = 0, otherDays = 0, target = 0, wakeDay = 0
    var missingList = 0, wrongList = 0, rawStages = 0, parsedStages = 0, shortStages = 0
    var mappedStages = 0, uniqueStages = 0, onlyInBed = 0, crossMidnight = 0
    var stageIDRevisions = 0, unsupportedStates = 0, suspectUnits = 0
    var nonObjectValues = 0, asleepStartingOnDay = 0, asleepStartingEarlier = 0, awakeOnly = 0
    var expected = [String: Date]()
    let requestedDays: Int
    private(set) var wakeDays = Set<Date>()
    private(set) var stagedWakeDays = Set<Date>()

    init(_ items: [MiItem], day: DayWindow) {
        rows = items.count
        requestedDays = day.dayCount
        let calendar = day.calendar
        var previous = [String: Date]()
        for item in items {
            let object = item.valueData.flatMap(MiJSON.object)
            if object == nil { nonObjectValues += 1 }
            let payload = object ?? [:]
            guard let s = MiParser.sleepSessions([item]).first else { unparsed += 1; continue }
            if abs(s.startAt.timeIntervalSince1970) >= 1e11 || abs(s.endAt.timeIntervalSince1970) >= 1e11 {
                suspectUnits += 1
            }
            guard s.endAt > s.startAt else { badIntervals += 1; continue }
            guard (s.startAt < day.end && s.endAt > day.start) || day.contains(s.endAt) else { otherDays += 1; continue }
            target += 1
            let endsInWindow = day.contains(s.endAt)
            let wakeDate = calendar.startOfDay(for: s.endAt)
            if endsInWindow {
                wakeDay += 1
                wakeDays.insert(wakeDate)
            }
            if s.startAt < day.start && s.endAt > day.start { crossMidnight += 1 }
            if let list = payload["items"] as? [Any] {
                rawStages += list.count
                if !(list is [[String: Any]]) { wrongList += 1 }
                for stage in list.compactMap({ $0 as? [String: Any] }) {
                    if !(2...5).contains(MiJSON.int(stage["state"]) ?? -1) { unsupportedStates += 1 }
                }
            } else if payload["items"] == nil { missingList += 1 } else { wrongList += 1 }
            parsedStages += s.segments.count
            shortStages += s.segments.filter { $0.minutes == 0 }.count
            let stages = TypeMapper.sleepSamples(s).filter { $0.value != .inBed }
            if endsInWindow && !stages.isEmpty { stagedWakeDays.insert(wakeDate) }
            if stages.isEmpty { onlyInBed += 1 }
            else if stages.allSatisfy({ $0.value == .awake }) { awakeOnly += 1 }
            mappedStages += stages.count
            for sample in stages {
                if let old = previous[sample.id] {
                    if old != sample.end { stageIDRevisions += 1 }
                } else {
                    previous[sample.id] = sample.end
                    if sample.value != .awake {
                        if day.contains(sample.start) { asleepStartingOnDay += 1 }
                        if sample.start < day.start { asleepStartingEarlier += 1 }
                    }
                }
            }
        }
        uniqueStages = previous.count
        expected = previous
    }

    var finding: String {
        if rows == 0 { return "此次完整查询在整个睡眠窗口返回零条，可先核对区域和起床日。" }
        if target == 0 {
            if unparsed + badIntervals + suspectUnits > 0 { return "收到了记录，但未识别出目标会话。请先看解析和时间字段。" }
            return "只识别到相邻日期的会话，接口在这个窗口没有返回可匹配的目标会话。"
        }
        if onlyInBed == target { return "目标会话全部只映射出卧床，HealthMi 无法据此计算睡着时长。" }
        if awakeOnly + onlyInBed == target { return "目标会话只映射出卧床或清醒，没有可累计的睡着分期。" }
        if shortStages > 0 || parsedStages < rawStages {
            return "已定位到写入前的损失，请看下面原始、解析、映射三列及仅卧床会话数。"
        }
        if onlyInBed > 0 { return "部分会话仅映射出卧床，请核对云端分期条目和小米 App 的同日起床记录。" }
        if asleepStartingEarlier > 0 && asleepStartingOnDay == 0 {
            return "已映射出睡着分期，但这些分期都在其他日期开始。HealthMi 每日趋势按分期开始日期统计。"
        }
        return "目标睡眠已经走到映射阶段，可进一步与手机已存样本和显示日期对照。"
    }

    var lines: [String] { [
        "定位：" + finding,
        "含相邻日的云端记录 \(rows)，value 不是可解析对象 \(nonObjectValues)，未解析为会话 \(unparsed)，无效起止 \(badIntervals)，仅相邻日 \(otherDays)，疑似时间单位异常 \(suspectUnits)",
        "目标日相关会话 \(target)，目标日起床 \(wakeDay)，跨入目标日 \(crossMidnight)，仅映射出卧床 \(onlyInBed)",
        "按起床日覆盖：\(requestedDays) 天中，有睡眠记录 \(wakeDays.count) 天，有可映射分期 \(stagedWakeDays.count) 天",
        "目标会话缺少 items \(missingList)，items 格式异常 \(wrongList)，未识别的分期编码 \(unsupportedStates)",
        "目标分期条目 \(rawStages) → 解析 \(parsedStages) → 映射 \(mappedStages) → 本批唯一 \(uniqueStages)，因不足半分钟过滤 \(shortStages)，同 ID 结束时间有变化 \(stageIDRevisions)",
        "仅有清醒分期的目标会话 \(awakeOnly)，去重后睡着分期按开始日归属：起床当日起始 \(asleepStartingOnDay)，更早日期起始 \(asleepStartingEarlier)"
    ] }
}

struct PulseReport {
    let rows: Int, parsed: Int, mapped: Int
    var outside = 0, missingTime = 0, suspectUnits = 0, nestedWithoutBPM = 0, unique = 0, different = 0
    var expected = [String: Date]()
    init(_ items: [MiItem], resting: Bool, day: DayWindow) {
        rows = items.count
        let points = MiParser.heartRateSamples(resting ? [] : items, restingItems: resting ? items : [])
        parsed = points.count
        mapped = points.compactMap(TypeMapper.heartRateSample).count
        var first = [String: Double]()
        for (item, p) in zip(items, points) {
            let raw = item.valueData.flatMap(MiJSON.object) ?? [:]
            if raw["bpm"] == nil && raw["items"] is [Any] { nestedWithoutBPM += 1 }
            if p.timestamp.timeIntervalSince1970 == 0 { missingTime += 1 }
            if abs(p.timestamp.timeIntervalSince1970) >= 1e11 { suspectUnits += 1 }
            guard day.contains(p.timestamp) else { outside += 1; continue }
            guard let mapped = TypeMapper.heartRateSample(p) else { continue }
            if let old = first[mapped.id] {
                if old != mapped.value { different += 1 }
            } else {
                first[mapped.id] = mapped.value
                expected[mapped.id] = p.timestamp
            }
        }
        unique = first.count
    }
    var finding: String {
        if rows == 0 { return "该心率接口在所选日返回零条。" }
        if mapped == 0 { return "接口返回了记录，当前映射没有产生有效心率点。请看数值字段和嵌套结构计数。" }
        if unique == 0 { return "已映射的点均未落到所选日，请看时间字段和单位。" }
        if different > 0 { return "已确认有数值不同的点因同秒标识相同而合并。" }
        if mapped < parsed { return "已经定位到解析之后、写入之前有心率点被过滤。" }
        return "已映射出目标日心率，可与手机已存样本对照。"
    }
    var lines: [String] { [
        "定位：" + finding,
        "云端 \(rows) → 解析 \(parsed) → 正值可映射 \(mapped)，落到目标日期外 \(outside)（时间为零 \(missingTime)，疑似时间单位异常 \(suspectUnits)）",
        "目标日同类型按秒去重后 \(unique)，与同秒首条数值不同而合并 \(different)，只有嵌套列表且缺少顶层 bpm \(nestedWithoutBPM)"
    ] }
}
