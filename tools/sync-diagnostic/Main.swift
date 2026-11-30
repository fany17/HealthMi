import AppKit
import Foundation

private func prompt(_ text: String) -> String {
    print(text, terminator: " ")
    fflush(stdout)
    return (readLine() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
}

@MainActor
private final class Runner: NSObject, NSApplicationDelegate {
    let day: DayWindow
    let region: MiRegion
    let export: URL?
    let freshLogin: Bool
    let comparison: DayWindow?
    let sleepOnly: Bool
    init(day: DayWindow, region: MiRegion, export: URL?, freshLogin: Bool, comparison: DayWindow?, sleepOnly: Bool) {
        self.day = day; self.region = region; self.export = export; self.freshLogin = freshLogin
        self.comparison = comparison
        self.sleepOnly = sleepOnly
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            do {
                let cache = SessionCache()
                let saved = freshLogin ? nil : try cache.load(region: region)
                let cloud: ReadOnlyCloud
                if let saved {
                    cloud = try ReadOnlyCloud.restore(saved, region: region)
                    print("已复用 Mac 钥匙串中的运动健康服务会话。")
                } else {
                    let login = LoginWindow()
                    cloud = try await login.authorize(region: region)
                    withExtendedLifetime(login) {}
                    do {
                        try cache.save(await cloud.savedSession(), region: region)
                        print("运动健康服务会话已保存在 Mac 钥匙串，可供后续查询复用。")
                    } catch {
                        print((error as? SessionCacheError)?.label ?? "本机会话保存失败")
                    }
                }
                var expected = [QueryKey: [String: Date]]()
                var skipReason: String?
                var failed = false
                print("—— 只读诊断摘要开始 ——")
                for key in (sleepOnly ? [.sleep] : QueryKey.allCases) {
                    if let skipReason { print("\(key.label) · \(skipReason)，未查询"); continue }
                    let before = await (cloud.requests, cloud.pages)
                    var phase = "主查询"
                    do {
                        let rows = try await cloud.fetch(key, day: day)
                        print("\(key.label) · 分页已结束")
                        let lines: [String]
                        if key == .sleep {
                            let report = SleepReport(rows, day: day)
                            lines = report.lines
                            expected[key] = report.expected
                        } else {
                            let report = PulseReport(rows, resting: key == .resting, day: day)
                            lines = report.lines
                            expected[key] = report.expected
                        }
                        for line in lines { print("  " + line) }
                        if let comparison {
                            phase = "短范围对照"
                            let narrow = try await cloud.fetch(key, day: comparison)
                            print("  " + WindowComparison(wide: rows, narrow: narrow, window: comparison.bounds(for: key)).line)
                            if key == .sleep {
                                for (name, input) in [("长窗口", rows), ("短窗口", narrow)] {
                                    let report = SleepReport(input, day: comparison)
                                    print("  \(name)同一起床日 · 原始 \(report.wakeDay)，合并后 \(report.mergedWakeSessions)，卧床 \(report.mappedBeds)，清醒 \(report.mappedAwake)，睡着分期 \(report.uniqueStages - report.mappedAwake)")
                                }
                            }
                        }
                    } catch {
                        failed = true
                        let reason = error as? MiAPIError ?? .network
                        print("\(key.label) · \(phase)未完成：\(reason.label)")
                        switch reason {
                        case .auth, .http(401), .http(403), .service(401), .service(403), .service(70016): skipReason = "上一步认证失败"
                        case .http(429), .service(429): skipReason = "小米服务已限流"
                        default: break
                        }
                    }
                    print("  请求 \(await cloud.requests - before.0)，已解析页 \(await cloud.pages - before.1)")
                }
                await cloud.close()
                if let export {
                    if let parser = XMLParser(contentsOf: export),
                       let lines = try? ExportComparison(expected: expected).read(parser) {
                        for line in lines { print(line) }
                    } else { failed = true; print("本地苹果健康 XML 未能完整读完，比对结果未知。") }
                } else { print("手机 HealthKit 已存样本、前后台调度与界面显示：未检查。") }
                print("—— 只读诊断摘要结束 ——")
                exit(failed ? 1 : 0)
            } catch {
                let reason = (error as? SessionCacheError)?.label ?? (error as? MiAPIError ?? .network).label
                print("登录或服务会话未完成：\(reason)。未取得真实查询结果。")
                exit(1)
            }
        }
    }
}

@main @MainActor
enum Diagnostic {
    static func main() {
        var args = Array(CommandLine.arguments.dropFirst())
        let sleepOnly = args.contains("--sleep-only")
        args.removeAll { $0 == "--sleep-only" }
        if args == ["--self-test"] {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task {
                do { try await Checks.run(); try await checkTransport(); exit(0) }
                catch { print("离线自检失败：\(error)"); exit(1) }
            }
            app.run()
            return
        }
        let usage = "用法：诊断脚本 [--region cn|ru|de|i2|sg|us] [--date YYYY-MM-DD] [--start-date YYYY-MM-DD] [--compare-date YYYY-MM-DD] [--apple-health-xml 本机导出.xml] [--login cached|fresh]，或 --self-test"
        if args == ["--help"] { print(usage + "\n--sleep-only 仅查询睡眠"); return }
        var options = [String: String]()
        guard args.count.isMultiple(of: 2) else { print(usage); exit(2) }
        for i in stride(from: 0, to: args.count, by: 2) {
            guard ["--region", "--date", "--start-date", "--compare-date", "--apple-health-xml", "--login"].contains(args[i]), options[args[i]] == nil
            else { print(usage); exit(2) }
            options[args[i]] = args[i+1]
        }
        guard ["cached", "fresh"].contains(options["--login"] ?? "cached") else { print(usage); exit(2) }
        let rawRegion = options["--region"] ?? prompt("小米区域 cn 中国 / ru / de / i2 / sg / us（回车为 cn）：")
        guard let region = MiRegion(rawValue: rawRegion.isEmpty ? "cn" : rawRegion) else { print("区域无效。"); exit(2) }
        let now = Date()
        let today = DayWindow.formatter(region).string(from: now)
        let rawDay = options["--date"] ?? prompt("缺失睡眠的起床日期 YYYY-MM-DD（回车为 \(today)）：")
        let date = rawDay.isEmpty ? today : rawDay
        guard let day = try? DayWindow(date: date, region: region, now: now, startDate: options["--start-date"]) else { print(MiAPIError.invalidDate.label); exit(2) }
        var comparison: DayWindow?
        if let target = options["--compare-date"] {
            guard options["--start-date"] != nil, let short = try? DayWindow(date: target, region: region, now: now),
                  day.contains(short.start), short.sleepStart >= day.sleepStart, short.sleepEnd <= day.sleepEnd
            else { print("请指定包含对照日及其睡眠查询边界的完整日期范围。"); exit(2) }
            comparison = short
        }
        let export = options["--apple-health-xml"].map { URL(fileURLWithPath: $0) }
        if let export, !FileManager.default.isReadableFile(atPath: export.path) { print("无法读取选中的本地 XML 文件。"); exit(2) }
        let period = options["--start-date"].map { "\($0) 至 \(date)" } ?? date
        let scope = sleepOnly ? "睡眠" : "心率和睡眠"
        print("检查 \(region.displayName) / \(period) 的\(scope)。睡眠查询从 \(DayWindow.formatter(region).string(from: day.sleepStart)) 至 \(DayWindow.formatter(region).string(from: day.sleepEnd.addingTimeInterval(-1)))（含）。")
        if let target = options["--compare-date"] { print("使用同一服务会话另外查询 \(target)，对照重叠范围的条目数。") }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let runner = Runner(day: day, region: region, export: export, freshLogin: options["--login"] == "fresh", comparison: comparison, sleepOnly: sleepOnly)
        app.delegate = runner
        withExtendedLifetime(runner) { app.run() }
    }
}
