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
    init(day: DayWindow, region: MiRegion, export: URL?) {
        self.day = day; self.region = region; self.export = export
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            do {
                let login = LoginWindow()
                let grant = try await login.authorize()
                withExtendedLifetime(login) {}
                let cloud = try await ReadOnlyCloud.connect(grant, region: region)
                var expected = [QueryKey: [String: Date]]()
                var skipReason: String?
                var failed = false
                print("—— 只读诊断摘要开始 ——")
                for key in QueryKey.allCases {
                    if let skipReason { print("\(key.label) · \(skipReason)，未查询"); continue }
                    let before = await (cloud.requests, cloud.pages)
                    do {
                        let rows = try await cloud.fetch(key, day: day)
                        print("\(key.label) · 查询完整")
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
                    } catch {
                        failed = true
                        let reason = error as? MiAPIError ?? .network
                        print("\(key.label) · 未完成：\(reason.label)")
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
                print("登录或服务会话未完成：\((error as? MiAPIError ?? .network).label)。未取得真实查询结果。")
                exit(1)
            }
        }
    }
}

@main @MainActor
enum Diagnostic {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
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
        let usage = "用法：诊断脚本 [--region cn|ru|de|i2|sg|us] [--date YYYY-MM-DD] [--apple-health-xml 本机导出.xml]，或 --self-test"
        if args == ["--help"] { print(usage); return }
        var options = [String: String]()
        guard args.count.isMultiple(of: 2) else { print(usage); exit(2) }
        for i in stride(from: 0, to: args.count, by: 2) {
            guard ["--region", "--date", "--apple-health-xml"].contains(args[i]), options[args[i]] == nil
            else { print(usage); exit(2) }
            options[args[i]] = args[i+1]
        }
        let rawRegion = options["--region"] ?? prompt("小米区域 cn 中国 / ru / de / i2 / sg / us（回车为 cn）：")
        guard let region = MiRegion(rawValue: rawRegion.isEmpty ? "cn" : rawRegion) else { print("区域无效。"); exit(2) }
        let today = DayWindow.formatter(region).string(from: Date())
        let rawDay = options["--date"] ?? prompt("缺失睡眠的起床日期 YYYY-MM-DD（回车为 \(today)）：")
        let date = rawDay.isEmpty ? today : rawDay
        guard let day = try? DayWindow(date: date, region: region) else { print(MiAPIError.invalidDate.label); exit(2) }
        let export = options["--apple-health-xml"].map { URL(fileURLWithPath: $0) }
        if let export, !FileManager.default.isReadableFile(atPath: export.path) { print("无法读取选中的本地 XML 文件。"); exit(2) }
        print("检查 \(region.displayName) / \(date) 的心率，以及覆盖这一天的睡眠。原始数据只在本机内存处理。")
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let runner = Runner(day: day, region: region, export: export)
        app.delegate = runner
        withExtendedLifetime(runner) { app.run() }
    }
}
