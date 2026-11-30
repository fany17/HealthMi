import Foundation
import WebKit

@MainActor
func checkTransport() async throws {
    func cookies(_ token: String, domain: String = "account.xiaomi.com") -> [HTTPCookie] {
        [("userId", "fixture-user"), ("passToken", token), ("unrelated", "fixture-DO-NOT-SEND")].map {
            HTTPCookie(properties: [.domain: domain, .path: "/", .name: $0.0, .value: $0.1, .secure: "TRUE"])!
        }
    }
    let dataStore = WKWebsiteDataStore.nonPersistent()
    for cookie in cookies("fixture-success") {
        await withCheckedContinuation { continuation in
            dataStore.httpCookieStore.setCookie(cookie) { continuation.resume() }
        }
    }
    let stored: [HTTPCookie] = await withCheckedContinuation { continuation in
        dataStore.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
    }
    try verify(ReadOnlyCloud.loginCredentials(from: stored) != nil, "临时 WebKit Cookie 可按手机端方式识别登录")
    try verify(ReadOnlyCloud.loginCredentials(from: cookies("fixture-success", domain: "account.xiaomi.com.invalid")) == nil,
               "相似域名的凭据不会用于小米登录")
    do {
        _ = try await ReadOnlyCloud.login(cookies: [], protocols: [FixtureProtocol.self])
        throw CheckError(description: "缺少凭据仍发出登录请求")
    } catch LoginExchangeError.missingCookies { try verify(true, "未登录时明确报告缺少网页登录凭据") }
    let grant = try await ReadOnlyCloud.login(cookies: stored, protocols: [FixtureProtocol.self])
    try verify(grant.secret == FixtureProtocol.secret && grant.callback.path == "/fixture-only",
               "WebKit 凭据经 HTTP 交换流程连接模拟服务，仅传递必要 Cookie")
    for token in ["fixture-rejected", "fixture-missing", "fixture-external", "fixture-format", "fixture-timeout", "fixture-http"] {
        do {
            _ = try await ReadOnlyCloud.login(cookies: cookies(token), protocols: [FixtureProtocol.self])
            throw CheckError(description: "错误的登录响应被视为成功")
        } catch MiAPIError.service(70016) where token == "fixture-rejected" {
            try verify(true, "登录被拒时保留服务状态码")
        } catch LoginExchangeError.missingFields where token == "fixture-missing" {
            try verify(true, "登录响应缺少服务字段时明确失败")
        } catch MiAPIError.untrustedDestination where token == "fixture-external" {
            try verify(true, "登录交换拒绝携带凭据跳转到外部地址")
        } catch LoginExchangeError.malformedResponse where token == "fixture-format" {
            try verify(true, "登录页 HTML 与成功服务响应分开处理")
        } catch LoginExchangeError.timedOut where token == "fixture-timeout" {
            try verify(true, "登录超时返回可重试错误")
        } catch MiAPIError.http(503) where token == "fixture-http" {
            try verify(true, "登录 HTTP 错误保留状态码")
        }
    }
    let retried = try await ReadOnlyCloud.login(cookies: stored, protocols: [FixtureProtocol.self])
    try verify(retried.secret == FixtureProtocol.secret, "失败后可复用当前窗口的登录凭据重试")
    let day = try DayWindow(date: "2025-11-02", region: .cn, now: Date(timeIntervalSince1970: 1_800_000_000))
    let cloud = try await ReadOnlyCloud.connect(grant, region: .cn, protocols: [FixtureProtocol.self])
    for kind in QueryKey.allCases {
        try verify(try await cloud.fetch(kind, day: day).isEmpty, "加密查询和完整返回 · " + kind.label)
    }
    let counts = await (cloud.requests, cloud.pages)
    try verify(counts == (4, 4), "两页睡眠和各一页心率，无自动重复请求")
    let cache = SessionCache(service: "com.healthmi.readonlydiagnostic.self-test." + UUID().uuidString)
    defer { try? cache.remove(region: .cn) }
    let saved = await cloud.savedSession()
    try cache.save(saved, region: .cn)
    guard let reloaded = try cache.load(region: .cn) else { throw CheckError(description: "无法读回测试会话") }
    try verify(reloaded.secret == saved.secret && reloaded.cookies == saved.cookies &&
               !reloaded.cookies.contains("passToken"), "本机钥匙串可读回服务会话，保存内容仅含服务凭据")
    try verify(try cache.load(region: .us) == nil, "会话缓存按小米区域区分")
    try cache.save(saved, region: .cn)
    let restored = try ReadOnlyCloud.restore(reloaded, region: .cn, protocols: [FixtureProtocol.self])
    let restoredRows = try await restored.fetch(.pulse, day: day)
    let restoredRequests = await restored.requests
    try verify(restoredRows.isEmpty && restoredRequests == 1,
               "恢复服务会话后可直接查询模拟接口")
    await restored.close()
    await cloud.close()
    let bad = HealthGrant(secret: FixtureProtocol.secret, callback: URL(string: "https://account.xiaomi.com/fixture-redirect")!)
    do {
        _ = try await ReadOnlyCloud.connect(bad, region: .cn, protocols: [FixtureProtocol.self])
        throw CheckError(description: "未拒绝跨域跳转")
    } catch MiAPIError.untrustedDestination { try verify(true, "服务回调拒绝跳转到外部网站") }
    try await checkPullTransport()
}

private func checkPullTransport() async throws {
    let now = Date(timeIntervalSince1970: Double(FixtureProtocol.afterLastDay - 1))
    let month = try DayWindow(date: "2025-11-30", region: .cn, now: now, startDate: "2025-11-01")
    let short = try DayWindow(date: "2025-11-29", region: .cn, now: now)
    func connect(_ scenario: FixtureProtocol.PullCase) throws -> ReadOnlyCloud {
        let saved = SavedServiceSession(region: "cn", secret: FixtureProtocol.secret, cookies: scenario.cookie)
        return try ReadOnlyCloud.restore(saved, region: .cn, protocols: [FixtureProtocol.self])
    }

    let sameSession = try connect(.records)
    for key in QueryKey.allCases {
        let before = await sameSession.pages
        let wide = try await sameSession.fetch(key, day: month)
        let widePages = await sameSession.pages - before
        try verify(widePages == 2 && wide.count == 4 && wide.first?.time == FixtureProtocol.firstSecond &&
                   wide.last?.time == FixtureProtocol.afterLastDay - 1,
                   "\(key.label) · 30 天两页有数据，保留首尾秒并排除两端之外的记录")

        let narrow = try await sameSession.fetch(key, day: short)
        let diff = WindowComparison(wide: wide, narrow: narrow, window: short.bounds(for: key))
        try verify(diff.wideInWindow == 2 && diff.narrowInWindow == 2 && diff.narrowTotal == 2 && diff.wideWithoutTime == 0,
                   "\(key.label) · 同一会话中，30 天结果切片和短范围查询匹配")

        if key == .sleep {
            let sleep = SleepReport(wide, day: month)
            try verify(sleep.requestedDays == 30 && sleep.wakeDay == 4 && sleep.wakeDays.count == 3 &&
                       sleep.stagedWakeDays.count == 2 && sleep.onlyInBed == 2,
                       "睡眠按起床日去重覆盖，同日多条会话与仅卧床分别计数")
            let absent = MiItem(valueData: nil)
            let zero = WindowComparison(wide: wide + [absent], narrow: [], window: short.bounds(for: key))
            try verify(zero.wideInWindow == 2 && zero.narrowTotal == 0 && zero.wideWithoutTime == 1,
                       "短范围返回零条而长范围按日期有数据时保留差值，无法归类的条目另计")
        }
    }
    await sameSession.close()

    for scenario: FixtureProtocol.PullCase in [.missingList, .malformedList, .invalidMore, .failedSecondPage, .malformedRow, .invalidRowTime] {
        let cloud = try connect(scenario)
        do {
            _ = try await cloud.fetch(.sleep, day: month)
            throw CheckError(description: "异常页被报为查询成功")
        } catch MiAPIError.missingList where [.missingList, .malformedList, .failedSecondPage].contains(scenario) {
            let pages = await cloud.pages
            try verify(pages == (scenario == .failedSecondPage ? 1 : 0), "取数 · \(scenario.rawValue) 返回错误，保留已成功页数")
        } catch MiAPIError.invalidResponse where [.invalidMore, .malformedRow, .invalidRowTime].contains(scenario) {
            let pages = await cloud.pages
            try verify(pages == 0, "取数 · \(scenario.rawValue) 拒绝整页且不记为已解析")
        }
        await cloud.close()
    }
}
