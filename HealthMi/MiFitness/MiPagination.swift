import Foundation

struct MiPage: Sendable {
    let items: [MiItem]
    let hasMore: Bool
    let nextKey: String?

    /// A missing terminal flag is permitted only if there is no continuation.
    /// Never interpret a malformed row list or an unknown flag as an empty page.
    static func decode(result: [String: Any], listKey: String,
                       makeItem: ([String: Any]) throws -> MiItem) throws -> MiPage {
        guard let rows = result[listKey] as? [[String: Any]] else {
            throw MiAPIError.invalidResponse("缺少有效的 \(listKey) 数组")
        }
        let cursor: String?
        switch result["next_key"] {
        case nil, is NSNull: cursor = nil
        case let s as String:
            cursor = s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : s
        case let n as NSNumber where MiJSON.controlInteger(n) != nil:
            cursor = n.stringValue
        default: throw MiAPIError.invalidResponse("分页游标格式异常")
        }
        let more: Bool
        switch result["has_more"] {
        case nil where cursor == nil: more = false
        case let n as NSNumber where n == 0 || n == 1: more = n == 1
        case let s as String where ["0", "1", "false", "true"].contains(s): more = s == "true" || s == "1"
        default: throw MiAPIError.invalidResponse("分页结束标记缺失或无法识别")
        }
        guard !more || cursor != nil else { throw MiAPIError.invalidResponse("仍有后续页但缺少游标") }
        let items = try rows.map { row in
            let item = try makeItem(row)
            // All supported record types read an object in value, either inline
            // or encoded as a JSON string. A broken row must not become a successful zero.
            guard row["value"] is [String: Any] || item.valueData.flatMap(MiJSON.object) != nil else {
                throw MiAPIError.invalidResponse("记录缺少可解析的 value 对象")
            }
            if row["time"] != nil, !(item.time.map { $0 > 0 && $0 < 100_000_000_000 } ?? false) {
                throw MiAPIError.invalidResponse("记录的 time 不是有效的秒时间戳")
            }
            return item
        }
        return MiPage(items: items, hasMore: more, nextKey: cursor)
    }
}

/// 数据和运动接口共用同一保护；200 是每次查询的页数上限，不是天数。
enum MiPagination {
    static let maxPages = 200
    static func fetch(
        delayNanoseconds: UInt64 = 200_000_000,
        load: @Sendable (String?) async throws -> MiPage
    ) async throws -> [MiItem] {
        var items: [MiItem] = []
        var cursor: String?
        var seen = Set<String>()
        for pageNumber in 1...maxPages {
            try Task.checkCancellation()
            let page = try await load(cursor)
            try Task.checkCancellation()
            items.append(contentsOf: page.items)
            guard page.hasMore else { return items }
            guard let next = page.nextKey, !next.isEmpty else {
                throw MiAPIError.invalidResponse("分页仍有后续数据但缺少游标，未提交本次进度")
            }
            guard seen.insert(next).inserted else { throw MiAPIError.cursorLoop }
            guard pageNumber < maxPages else { throw MiAPIError.paginationLimit }
            cursor = next
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        throw MiAPIError.paginationLimit
    }
}
