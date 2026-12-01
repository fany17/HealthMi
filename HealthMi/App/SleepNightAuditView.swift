import HealthKit
import SwiftUI
import UIKit

struct SleepNightAuditView: View {
    let date: Date
    let region: MiRegion
    @Environment(AppModel.self) private var model
    @State private var work: Task<Void, Never>?
    @State private var short: SleepWindowResult?
    @State private var wide: SleepWindowResult?
    @State private var expected: [HKCategorySample] = []
    @State private var stored: SleepReadback?
    @State private var accountScope: String?
    @State private var status = ""
    @State private var failures: [String] = []

    private var dayLabel: String {
        let parts = SyncDateRange.calendar(in: region.timeZone).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    var body: some View {
        List {
            Section {
                LabeledContent("起床日", value: dayLabel)
                LabeledContent("小米区域", value: "\(region.displayName) · \(region.timeZone.identifier)")
                Button("比较单晚与整月的睡眠记录") { work = Task { await check() } }
                    .disabled(work != nil)
                if work != nil { ProgressView() }
                if !status.isEmpty { Text(status) }
                ForEach(failures, id: \.self) { Text($0).foregroundStyle(.secondary) }
            } footer: {
                Text("两次查询都只读小米睡眠，并包含相邻日期以覆盖跨午夜的记录。")
            }
            if let short { window("单晚接口返回", short) }
            if let wide { window("整月接口返回", wide) }
            if let short, let wide {
                Section("同一起床日的对照") {
                    Text("仅单晚返回 \(short.uniqueRowCount(comparedTo: wide)) 行，仅整月返回 \(wide.uniqueRowCount(comparedTo: short)) 行。")
                    if !wide.scoredDays.isEmpty {
                        Text("月查询中原始记录有评分的日期：\(wide.scoredDays.map(String.init).joined(separator: "、")) 日")
                    }
                    if expected.isEmpty {
                        Text(short.target.isEmpty && wide.target.isEmpty
                             ? "两个窗口都没有返回可归到这天的记录。"
                             : "接口返回了这天的原始记录，但无法映射成有效的睡眠区间。")
                    } else {
                        let beds = expected.filter { $0.value == HKCategoryValueSleepAnalysis.inBed.rawValue }.count
                        let awake = expected.filter { $0.value == HKCategoryValueSleepAnalysis.awake.rawValue }.count
                        Text("合并后可写入：卧床 \(beds) 段、清醒 \(awake) 段、睡着分期 \(expected.count - beds - awake) 段。")
                        if let stored {
                            Text("苹果健康中可读到相符的 \(stored.matched) 段，可补入 \(stored.missing.count) 段，与已有记录冲突并保留原样的 \(stored.protected) 段。")
                            if !stored.missing.isEmpty {
                                Button("补入这晚缺少的 \(stored.missing.count) 段") { work = Task { await repair() } }
                                    .disabled(work != nil || model.isSyncing)
                            }
                        }
                    }
                    Button("复制核对结果") { UIPasteboard.general.string = summary }
                        .disabled(work != nil)
                }
            }
        }
        .navigationTitle("核对这晚睡眠")
        .onDisappear { work?.cancel() }
    }

    private func detail(_ result: SleepWindowResult) -> String {
        "\(result.label)\n已到末页，共 \(result.pages) 页、\(result.rows.count) 行；其中归到目标日 \(result.target.values.reduce(0, +)) 行，有有效起止的 \(result.parsed) 行，合并后 \(result.sessions) 次睡眠。窗口中无法归日 \(result.unassigned) 行。"
    }

    private func window(_ title: String, _ result: SleepWindowResult) -> some View {
        Section { Text(detail(result)) } header: { Text(title) }
    }

    private var summary: String {
        var lines = ["起床日 \(dayLabel) · \(region.rawValue)"]
        if let short { lines.append("单晚 " + detail(short)) }
        if let wide { lines.append("整月 " + detail(wide)) }
        if let short, let wide {
            lines.append("仅单晚 \(short.uniqueRowCount(comparedTo: wide)) 行；仅整月 \(wide.uniqueRowCount(comparedTo: short)) 行；可映射 \(expected.count) 段。")
        }
        if let stored { lines.append("可读相符 \(stored.matched) 段；可补 \(stored.missing.count) 段；保护 \(stored.protected) 段。") }
        return (lines + failures + [status]).joined(separator: "\n")
    }

    @MainActor private func check() async {
        defer { work = nil }
        short = nil; wide = nil; stored = nil; expected = []; failures = []; accountScope = nil
        status = "正在连接小米运动健康…"
        do {
            let now = Date()
            let night = try SyncDateRange(start: date, end: date, timeZone: region.timeZone, now: now)
            let month = try SleepPull.month(containing: date, zone: region.timeZone, now: now)
            guard let cred = CredentialStore.load() else { throw AppError.noCredentials }
            accountScope = BackfillScope.key(userID: cred.userId, region: region)
            let client = try await model.sleepAuditClient(region: region, userID: cred.userId)
            for (index, range) in [night, month].enumerated() {
                try Task.checkCancellation()
                let name = index == 0 ? "单晚" : "整月"
                status = "正在查询\(name)睡眠…"
                do {
                    let result = try await SleepNightAudit.fetch(SleepPull.window(for: range, now: now), night: night, client: client)
                    if index == 0 { short = result } else { wide = result }
                } catch {
                    try Task.checkCancellation()
                    failures.append("\(name)查询未完成 · " + AppModel.describeSyncError(error))
                    if (error as? MiAPIError)?.isAuthError == true { break }
                }
            }
            guard let short, let wide else { status = "接口对照未完成。"; return }
            expected = SleepNightAudit.samples(short: short, wide: wide, night: night)
            status = "两次接口查询均已到末页。"
            stored = try await SleepNightAudit.readback(expected, night: night)
        } catch {
            if !Task.isCancelled { failures.append(AppModel.describeSyncError(error)); if short == nil { status = "未完成核对。" } }
        }
    }

    @MainActor private func repair() async {
        defer { work = nil }
        guard !model.isSyncing else { status = "当前同步完成后可补入。"; return }
        model.isSyncing = true
        defer { model.isSyncing = false }
        do {
            guard let cred = CredentialStore.load(), region == .current,
                  accountScope == BackfillScope.key(userID: cred.userId, region: region) else { throw AppError.noCredentials }
            let store = HealthKitManager.healthStore, type = HKCategoryType(.sleepAnalysis)
            if store.authorizationStatus(for: type) == .notDetermined {
                try await store.requestAuthorization(toShare: [type], read: [type])
            }
            guard store.authorizationStatus(for: type) == .sharingAuthorized else { status = "未获得苹果健康的睡眠写入权限。"; return }
            let night = try SyncDateRange(start: date, end: date, timeZone: region.timeZone)
            let plan = try await SleepNightAudit.readback(expected, night: night)
            try Task.checkCancellation()
            try await HealthWriter().save(plan.missing)
            status = "本次保存 \(plan.missing.count) 段。"
            stored = nil
            stored = try await SleepNightAudit.readback(expected, night: night)
            status += " 已重新读取苹果健康。"
        } catch {
            if !Task.isCancelled { failures = ["补入或读回未完成 · " + AppModel.describeSyncError(error)] }
        }
    }
}
