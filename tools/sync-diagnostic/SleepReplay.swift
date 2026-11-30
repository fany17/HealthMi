import Foundation

@main enum SleepReplay {
    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count == 4, args[0] == "--region", let region = MiRegion(rawValue: args[1]),
              args[2] == "--date" else { throw MiAPIError.invalidDate }
        let day = try DayWindow(date: args[3], region: region)
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw MiAPIError.missingList
        }
        let items = try PageDecoder.decode(["code": 0, "result": ["data_list": rows]]).items
        let sessions = MiParser.sleepSessions(items)
        let wake = day.start...day.end.addingTimeInterval(-1)
        // SyncEngine.groupBySampleType retains the first external ID in the batch.
        func unique(_ samples: [HKCategorySample]) -> [HKCategorySample] {
            var seen = Set<String>()
            return samples.filter { seen.insert($0.id).inserted }
        }
        let current = unique(currentPhone(items, wake))
        let mac = SleepReport(items, day: day)
        let oldMac = MiSleepSession.handoffReconciled(sessions.filter {
            ($0.startAt < day.end && $0.endAt > day.start) || day.contains($0.endAt)
        }).flatMap(TypeMapper.handoffSleepSamples)
        let release = ReleaseParser.sleepSessions(items).filter { wake.contains($0.endAt) }.flatMap(TypeMapper.releaseSleepSamples)
        for (label, samples) in [("1.0 逐行", release), ("1.3.2 Mac（日期相交）", oldMac),
                                 ("1.3.2 iPhone", unique(handoffPhone(items, wake))), ("工作区 iPhone", current)] {
            let beds = samples.filter { $0.value == .inBed }.count
            let awake = samples.filter { $0.value == .awake }.count
            print("\(label) · 卧床 \(beds)，清醒 \(awake)，睡着分期 \(samples.count - beds - awake)")
        }
        for line in mac.lines { print(line) }
    }
}
