import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

// Optional user-selected, local Apple Health XML. Stream it instead of loading
// a multi-year export into memory. Only compare expected HealthMi identifiers.
final class ExportComparison: NSObject, XMLParserDelegate {
    private let expected: [QueryKey: [String: Date]]
    private let date = DateFormatter()
    private var key: QueryKey?
    private var endDate: String?
    private var heartValue: Int?
    private var matched: [QueryKey: Set<String>] = [:]
    private var revised: [QueryKey: Set<String>] = [:]
    private var seenSource = false
    private var appleDocument = false

    init(expected: [QueryKey: [String: Date]]) {
        self.expected = expected
        super.init()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
    }

    func read(_ parser: XMLParser) throws -> [String] {
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = self
        guard parser.parse(), appleDocument else { throw MiAPIError.invalidResponse("export") }
        var output = [seenSource ? "导出文件中识别到了 HealthMi 来源。" : "导出中未识别到名为 HealthMi 的相关来源；匹配结论受限。"]
        for kind in QueryKey.allCases {
            guard let entries = expected[kind] else { continue }
            output.append("\(kind.label) · 预计 ID \(entries.count)，导出中匹配 \(matched[kind]?.count ?? 0)，结束时间不同 \(revised[kind]?.count ?? 0)")
        }
        output.append("未匹配也可能是导出较早、来源名不同或导出省略了外部 ID，无法据此认定手机未写入。")
        return output
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        if element == "HealthData" { appleDocument = true }
        if element == "Record" {
            key = nil
            endDate = nil
            heartValue = nil
            guard attributes["sourceName"] == "HealthMi" else { return }
            switch attributes["type"] {
            case "HKCategoryTypeIdentifierSleepAnalysis": key = .sleep
            case "HKQuantityTypeIdentifierHeartRate": key = .pulse
            case "HKQuantityTypeIdentifierRestingHeartRate": key = .resting
            default: return
            }
            seenSource = true
            endDate = attributes["endDate"]
            if key == .pulse || key == .resting, let text = attributes["value"], let value = Double(text) {
                heartValue = Int(exactly: value)
            }
        } else if element == "MetadataEntry", let key, attributes["key"] == "HKExternalUUID",
                  let legacy = attributes["value"] {
            let id = expected[key]?[legacy] != nil ? legacy : heartValue.map { legacy + "_" + String($0) } ?? legacy
            guard let wanted = expected[key]?[id] else { return }
            matched[key, default: []].insert(id)
            if let endDate, let actual = date.date(from: endDate), abs(actual.timeIntervalSince(wanted)) >= 1 {
                revised[key, default: []].insert(id)
            }
        }
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        if element == "Record" { key = nil; endDate = nil }
    }
}
