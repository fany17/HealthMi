import XCTest
@testable import HealthMi

private actor PageFixture {
    var calls = 0
    let total: Int
    let repeated: Bool
    let missingCursor: Bool
    init(total: Int, repeated: Bool = false, missingCursor: Bool = false) {
        self.total = total; self.repeated = repeated; self.missingCursor = missingCursor
    }
    func load(_ cursor: String?) -> MiPage {
        calls += 1
        return MiPage(items: [], hasMore: calls < total, nextKey: missingCursor ? nil : (repeated ? "same" : "page-\(calls)"))
    }
}

final class MiPaginationTests: XCTestCase {
    func testPageEnvelopeFlagsAndOpaqueCursor() throws {
        func page(_ fields: [String: Any]) throws -> MiPage {
            try MiPage.decode(result: fields, listKey: "data_list") { _ in throw CancellationError() }
        }
        XCTAssertFalse(try page(["data_list": []]).hasMore)
        let opaque = "abc/\"+\\\n="
        let flags: [Any] = [true, 1, "1", "true"]
        for flag in flags { XCTAssertEqual(try page(["data_list": [], "has_more": flag, "next_key": opaque]).nextKey, opaque) }
        let body = MiAPIClient.dataString(startTime: 1, endTime: 2, key: "sleep", nextKey: opaque)
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        XCTAssertEqual(decoded["next_key"] as? String, opaque)
        let invalid: [[String: Any]] = [[:], ["data_list": [1]], ["data_list": [], "has_more": NSNull()],
            ["data_list": [], "has_more": 2], ["data_list": [], "has_more": true, "next_key": false],
            ["data_list": [], "next_key": "next"], ["data_list": [], "has_more": "true", "next_key": "  "]]
        for fields in invalid { XCTAssertThrowsError(try page(fields)) }
        XCTAssertNil(MiJSON.controlInteger(false))
        XCTAssertNil(MiJSON.controlInteger("oops"))
        XCTAssertNil(MiJSON.int("NaN"))
    }

    func testExactly200PagesCanComplete() async throws {
        let fixture = PageFixture(total: 200)
        _ = try await MiPagination.fetch(delayNanoseconds: 0) { await fixture.load($0) }
        let calls = await fixture.calls
        XCTAssertEqual(calls, 200)
    }

    func testPage201IsNeverRequestedAndPartialResultIsNotReturned() async {
        let fixture = PageFixture(total: 201)
        do {
            _ = try await MiPagination.fetch(delayNanoseconds: 0) { await fixture.load($0) }
            XCTFail("Expected pagination limit")
        } catch MiAPIError.paginationLimit {} catch { XCTFail("\(error)") }
        let calls = await fixture.calls
        XCTAssertEqual(calls, 200)
    }

    func testRepeatedCursorStillStopsTheQuery() async {
        let fixture = PageFixture(total: 201, repeated: true)
        do {
            _ = try await MiPagination.fetch(delayNanoseconds: 0) { await fixture.load($0) }
            XCTFail("Expected cursor loop")
        } catch MiAPIError.cursorLoop {} catch { XCTFail("\(error)") }
        let calls = await fixture.calls
        XCTAssertEqual(calls, 2)
    }

    func testMissingContinuationIsFailureNotPartialSuccess() async {
        let fixture = PageFixture(total: 2, missingCursor: true)
        do {
            _ = try await MiPagination.fetch(delayNanoseconds: 0) { await fixture.load($0) }
            XCTFail("Expected missing cursor error")
        } catch MiAPIError.invalidResponse {} catch { XCTFail("\(error)") }
    }

    func testCancellationStopsPageDelayBeforeAnotherRequest() async {
        let fixture = PageFixture(total: 200)
        let task = Task { try await MiPagination.fetch(delayNanoseconds: 60_000_000_000) { await fixture.load($0) } }
        while await fixture.calls == 0 { await Task.yield() }
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError {} catch { XCTFail("\(error)") }
        let calls = await fixture.calls
        XCTAssertEqual(calls, 1)
    }

    func testOfflineAndCancelledNetworkErrorsAreNotRetried() {
        XCTAssertFalse(MiAPIError.network(URLError(.notConnectedToInternet)).isRetriable)
        XCTAssertFalse(MiAPIError.network(URLError(.cancelled)).isRetriable)
        XCTAssertTrue(MiAPIError.network(URLError(.timedOut)).isRetriable)
        XCTAssertFalse(MiAPIError.api(code: 70016, message: nil).isRetriable)
        XCTAssertTrue(MiAPIError.http(401).isAuthError)
    }
}
