import Foundation

// Intercepts all requests from the test sessions. Every payload is generated here.
final class FixtureProtocol: URLProtocol {
    static let secret = Data([1, 2, 3, 4])
    static let firstSecond = 1_761_926_400  // 2025-11-01 00:00:00 +0800
    static let targetDay = 1_764_345_600  // 2025-11-29 00:00:00 +0800
    static let afterLastDay = 1_764_518_400  // 2025-12-01 00:00:00 +0800

    enum PullCase: String, CaseIterable {
        case empty = "service"
        case records, missingList, malformedList, invalidMore, failedSecondPage, denseMonth
        case malformedRow, invalidRowTime, denseSleepDays
        case sleepReports, failedReportPage

        var cookie: String { "serviceToken=fixture-\(rawValue)" }
    }

    enum FixtureError: Error { case unexpectedRequest, unexpectedCursor }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            let url = request.url!
            if url.host == "account.xiaomi.com" {
                try replyToLogin(path: url.path, query: url.query)
                return
            }
            guard url.host == "hlth.io.mi.com", ["/app/v1/data/get_fitness_data_by_time", "/app/v1/data/get_sport_records_by_time",
                                                "/app/v1/data/get_aggregated_fitness_data_by_time"].contains(url.path),
                  request.httpMethod == "POST",
                  let cookie = request.value(forHTTPHeaderField: "Cookie"),
                  let scenario = PullCase.allCases.first(where: { $0.cookie == cookie })
            else { throw FixtureError.unexpectedRequest }
            let (query, key) = try decodeRequest(path: url.path)
            var result = try url.path.hasSuffix("get_aggregated_fitness_data_by_time")
                ? makeReportPage(query, scenario: scenario) : makePage(query, scenario: scenario)
            if url.path.hasSuffix("get_sport_records_by_time") { result["sport_records"] = result.removeValue(forKey: "data_list") }
            let plain = try JSONSerialization.data(withJSONObject: ["code": 0, "result": result])
            reply(200, [:], Data(MiCrypto.rc4Crypt(key: key, payload: Array(plain))).base64EncodedData())
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }

    private func replyToLogin(path: String, query: String?) throws {
        switch path {
        case "/pass/serviceLogin":
            let cookiePrefix = "userId=fixture-user; passToken="
            guard request.httpMethod == "GET", query == "_json=true&sid=miothealth",
                  let header = request.value(forHTTPHeaderField: "Cookie"), header.hasPrefix(cookiePrefix)
            else { throw FixtureError.unexpectedRequest }
            var fields: [String: Any] = ["code": 0, "ssecurity": Self.secret.base64EncodedString(),
                                         "location": "https://account.xiaomi.com/fixture-only"]
            switch String(header.dropFirst(cookiePrefix.count)) {
            case "fixture-success": break
            case "fixture-header-key":
                fields.removeValue(forKey: "ssecurity")
                fields["location"] = "https://account.xiaomi.com/fixture-header-key"
            case "fixture-middle": fields["location"] = "https://account.xiaomi.com/fixture-middle"
            case "fixture-bad-hop": fields["location"] = "https://account.xiaomi.com/fixture-redirect"
            case "fixture-rejected": fields = ["code": 70016]
            case "fixture-missing": fields = ["code": 0]
            case "fixture-external": fields["location"] = "https://outside.invalid/blocked"
            case "fixture-format": reply(200, [:], Data("<html>Login</html>".utf8)); return
            case "fixture-timeout": client?.urlProtocol(self, didFailWithError: URLError(.timedOut)); return
            case "fixture-http": reply(503, [:], Data()); return
            default: throw FixtureError.unexpectedRequest
            }
            let json = try JSONSerialization.data(withJSONObject: fields)
            reply(200, ["Content-Type": "application/json"], Data("&&&START&&&".utf8) + json)
        case "/fixture-only":
            reply(200, ["Set-Cookie": PullCase.empty.cookie + "; Path=/; Secure"], Data())
        case "/fixture-header-key":
            let header = try JSONSerialization.data(withJSONObject: ["ssecurity": Self.secret.base64EncodedString()])
            reply(200, ["Extension-Pragma": String(decoding: header, as: UTF8.self),
                        "Set-Cookie": PullCase.empty.cookie + "; Path=/; Secure"], Data())
        case "/fixture-middle":
            guard request.value(forHTTPHeaderField: "Cookie")?.contains("passToken=") != true else { throw FixtureError.unexpectedRequest }
            reply(302, ["Set-Cookie": PullCase.empty.cookie + "; Path=/; Secure", "Location": "/fixture-end"], Data())
        case "/fixture-end":
            reply(200, [:], Data())
        case "/fixture-redirect":
            reply(302, ["Location": "https://outside.invalid/blocked"], Data())
        default:
            throw FixtureError.unexpectedRequest
        }
    }

    private func decodeRequest(path: String) throws -> ([String: Any], [UInt8]) {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let length = stream.read(&chunk, maxLength: chunk.count)
                if length == 0 { break }
                guard length > 0 else { throw FixtureError.unexpectedRequest }
                data.append(contentsOf: chunk.prefix(length))
            }
        }
        var form = URLComponents()
        form.percentEncodedQuery = String(decoding: data, as: UTF8.self)
        let fields = Dictionary(uniqueKeysWithValues: (form.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        guard let nonce = Data(base64Encoded: fields["_nonce"] ?? ""), nonce.count == 12,
              let cipher = Data(base64Encoded: fields["data"] ?? "") else { throw FixtureError.unexpectedRequest }
        let key = MiCrypto.genSignedNonce(ssecurity: Array(Self.secret), nonce: Array(nonce))
        guard fields["signature"] == MiCrypto.genSignature(method: "POST", path: path, values: fields, signedNonce: key),
              let query = MiJSON.object(from: Data(MiCrypto.rc4Crypt(key: key, payload: Array(cipher))))
        else { throw FixtureError.unexpectedRequest }
        return (query, key)
    }

    private func makePage(_ query: [String: Any], scenario: PullCase) throws -> [String: Any] {
        guard let kind = query["key"] as? String, let start = query["start_time"] as? Int,
              let end = query["end_time"] as? Int, start <= end else { throw FixtureError.unexpectedRequest }
        let rows = try Self.records(kind).filter { start...end ~= $0.time }.map(\.row)
        let offset: Int
        if let cursor = query["next_key"] {
            guard let cursor = cursor as? String, cursor.hasPrefix("fixture-"),
                  let parsed = Int(cursor.dropFirst("fixture-".count)), parsed > 0
            else { throw FixtureError.unexpectedCursor }
            offset = parsed
        } else { offset = 0 }

        switch scenario {
        case .denseMonth where end - start >= 7 * 86400,
             .denseSleepDays where end - start >= 86400:
            return ["data_list": [], "has_more": true, "next_key": "fixture-\(offset + 1)"]
        case .empty:
            if kind == "sleep" && offset == 0 {
                return ["data_list": [], "has_more": true, "next_key": "fixture-2"]
            }
            return ["data_list": [], "has_more": false]
        case .missingList:
            return ["has_more": false]
        case .malformedRow:
            return ["data_list": rows.prefix(1).map { $0 } + [["time": start, "value": "{"]], "has_more": false]
        case .invalidRowTime:
            return ["data_list": [["time": "not-a-timestamp", "value": ["bpm": 60]]], "has_more": false]
        case .malformedList:
            return ["data_list": ["rows": rows], "has_more": false]
        case .invalidMore where offset == 0:
            return ["data_list": rows.prefix(1).map { $0 }, "has_more": "unexpected", "next_key": "fixture-1"]
        case .failedSecondPage where offset > 0:
            return ["has_more": false]
        default:
            guard offset <= rows.count else { throw FixtureError.unexpectedCursor }
            let next = min(offset + 2, rows.count)
            let more = next < rows.count
            var page: [String: Any] = ["data_list": Array(rows[offset..<next]), "has_more": more]
            if more { page["next_key"] = "fixture-\(next)" }
            return page
        }
    }

    private func makeReportPage(_ query: [String: Any], scenario: PullCase) throws -> [String: Any] {
        // Report dates are floating UTC midnights, in seconds, with (start, end].
        guard query["tag"] as? String == "daily_report", query["key"] as? String == "sleep",
              query["start_time"] as? Int == Self.firstSecond + 8 * 3600 - 86400,
              query["end_time"] as? Int == Self.afterLastDay + 8 * 3600 - 86400,
              query["reverse"] as? Bool == true, query["limit"] as? Int == 100
        else { throw FixtureError.unexpectedRequest }
        let secondPage = query["next_key"] != nil
        if secondPage {
            guard query["next_key"] as? String == "fixture-report" else { throw FixtureError.unexpectedCursor }
            if scenario == .failedReportPage { return ["has_more": false] }
        }
        let day = secondPage ? Self.firstSecond : Self.targetDay
        let report: [String: Any] = ["time": day + 8 * 3600, "key": "sleep", "sid": "fixture-sensor",
            "value": ["total_duration": 30, "segment_details": [[
                "bedtime": day + 1800, "wake_up_time": day + 3600,
                "sleep_deep_duration": 30, "sleep_light_duration": 0, "sleep_rem_duration": 0
            ]]]]
        var page: [String: Any] = ["data_list": [report], "has_more": !secondPage]
        if !secondPage { page["next_key"] = "fixture-report" }
        return page
    }

    private static func records(_ kind: String) throws -> [(time: Int, row: [String: Any])] {
        switch kind {
        case "sleep":
            return [(firstSecond - 1, true), (firstSecond, true), (firstSecond + 3_600, false),
                    (targetDay + 3_600, false), (afterLastDay - 1, true), (afterLastDay, true)].map { end, staged in
                let start = end - 1_800
                let segments = staged ? [["start_time": start, "end_time": end, "state": 2]] : []
                return (end, ["time": end, "sid": "fixture-sensor", "value": [
                    "bedtime": start, "wake_up_time": end, "items": segments
                ]])
            }
        case "heart_rate", "resting_heart_rate", "sport":
            return [firstSecond - 1, firstSecond, targetDay, targetDay + 3_600, afterLastDay - 1, afterLastDay].map { time in
                (time, ["time": time, "value": ["bpm": 61, "date_time": time]])
            }
        default: throw FixtureError.unexpectedRequest
        }
    }

    private func reply(_ status: Int, _ headers: [String: String], _ body: Data) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
