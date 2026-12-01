import SwiftUI

struct SleepDialView: View {
    let region: MiRegion
    private var timeZone: TimeZone { region.timeZone }
    let refresh: Date?
    @Environment(\.scenePhase) private var scenePhase
    @State private var date = Date()
    @State private var day: SleepDay?
    @State private var failure: String?
    private var calendar: Calendar { SyncDateRange.calendar(in: timeZone) }

    private struct Query: Equatable {
        let date: Date
        let zone: String
        let refresh: Date?
        let active: Bool
    }

    var body: some View {
        Section("全天卧床") {
            DatePicker("日期", selection: $date, in: ...Date(), displayedComponents: .date)
            NavigationLink("核对这晚的小米睡眠") { SleepNightAuditView(date: date, region: region) }
            if let failure {
                Text("读取 Apple 健康失败：\(failure)").foregroundStyle(.secondary)
            } else if let day {
                if day.readings.isEmpty {
                    Text("Apple 健康没有这一天可读取的睡眠样本。").foregroundStyle(.secondary)
                } else {
                    dial(day)
                    LabeledContent("卧床合计", value: duration(day.merged { $0 == .bed }))
                    LabeledContent("睡着合计", value: duration(day.merged(\.asleep)))
                    ViewThatFits(in: .horizontal) {
                        HStack { legend(day) }
                        VStack(alignment: .leading) { legend(day) }
                    }
                    NavigationLink("查看完整时段与来源") {
                        List(day.readings) { reading in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(reading.kind.rawValue) · \(reading.source)").font(.headline)
                                Text("\(timestamp(reading.full.start)) 至 \(timestamp(reading.full.end))")
                                    .font(.subheadline)
                            }
                        }.navigationTitle("完整睡眠时段")
                    }
                }
                Text("\(timeZone.identifier) · 自然日 \(Int(day.interval.duration / 3600)) 小时 · Apple 健康")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                ProgressView("读取睡眠")
            }
        }
        .environment(\.timeZone, timeZone)
        .environment(\.calendar, calendar)
        .task(id: Query(date: date, zone: timeZone.identifier, refresh: refresh, active: scenePhase == .active)) {
            guard scenePhase == .active else { return }
            day = nil
            failure = nil
            do {
                let result = try await HealthKitReader.sleepDay(date, calendar: calendar)
                if !Task.isCancelled { day = result }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    @ViewBuilder private func legend(_ day: SleepDay) -> some View {
        ForEach(SleepDay.Kind.allCases.filter { kind in day.readings.contains { $0.kind == kind } }, id: \.self) { kind in
            Label {
                Text(kind.rawValue)
            } icon: {
                Circle().fill(color(kind)).frame(width: 8, height: 8)
            }.font(.footnote)
        }
    }

    private func duration(_ intervals: [DateInterval]) -> String {
        let seconds = Int(intervals.reduce(0) { $0 + $1.duration })
        if seconds > 0 && seconds < 60 { return "\(seconds) 秒" }
        return "\(seconds / 3600) 小时 \(seconds / 60 % 60) 分"
    }

    private func timestamp(_ instant: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "zh_CN")
        format.timeZone = timeZone
        format.dateFormat = "M月d日 HH:mm:ss (ZZZZ)"
        return format.string(from: instant)
    }

    private func color(_ kind: SleepDay.Kind) -> Color {
        switch kind {
        case .bed: .indigo
        case .awake: .orange
        case .core: .cyan
        case .deep: .blue
        case .rem: .pink
        case .unspecified: .gray
        }
    }

    private func dial(_ day: SleepDay) -> some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) * 0.37
            func angle(_ date: Date) -> Angle { .degrees(day.fraction(date) * 360 - 90) }
            let kinds = SleepDay.Kind.allCases
            for (index, kind) in kinds.enumerated() {
                let r = radius * (1 - 0.09 * CGFloat(index))
                let width = radius * (kind == .bed ? 0.095 : 0.072)
                if kind == .bed {
                    let rect = CGRect(x: center.x-r, y: center.y-r, width: 2*r, height: 2*r)
                    context.stroke(Path(ellipseIn: rect), with: .color(.secondary.opacity(0.15)), lineWidth: width)
                }
                for span in day.merged({ $0 == kind }) {
                    var path = Path()
                    path.addArc(center: center, radius: r, startAngle: angle(span.start), endAngle: angle(span.end), clockwise: false)
                    context.stroke(path, with: .color(color(kind)), lineWidth: width)
                }
            }
            for tick in day.ticks {
                let a = angle(tick.date).radians
                let labelRadius = radius * (tick.label.contains("①") ? 0.65 : 1.22)
                let point = CGPoint(x: center.x + labelRadius * cos(a), y: center.y + labelRadius * sin(a))
                context.draw(Text(tick.label).font(.caption), at: point)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("全天睡眠圆盘，外圈卧床，内圈睡眠分期。卧床 \(duration(day.merged { $0 == .bed }))，睡着 \(duration(day.merged(\.asleep)))。可查看完整时段与来源。")
    }
}
