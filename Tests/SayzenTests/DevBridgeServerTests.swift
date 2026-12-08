import XCTest
@testable import Sayzen

final class DevBridgeServerTests: XCTestCase {
    private func request(_ head: String, body: String = "") -> Data { Data((head.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n\r\n" + body).utf8) }

    func testRejectsBadContentLengths() {
        XCTAssertTrue(DevBridgeRequest.isMalformed(request("POST /invoke HTTP/1.1\nHost: 127.0.0.1:47800\nContent-Length: -1")))
        XCTAssertTrue(DevBridgeRequest.isMalformed(request("POST /invoke HTTP/1.1\nContent-Length: abc")))
        XCTAssertTrue(DevBridgeRequest.isMalformed(request("POST /invoke HTTP/1.1\nContent-Length: 2\nContent-Length: 3")))
        XCTAssertTrue(DevBridgeRequest.isMalformed(request("POST /invoke HTTP/1.1\nContent-Length: 999999999999")))
        XCTAssertTrue(DevBridgeRequest.isMalformed(request("POST /invoke HTTP/1.1\nTransfer-Encoding: chunked")))
        XCTAssertNil(DevBridgeRequest(request("POST /invoke HTTP/1.1\nContent-Length: -1", body: "{}")), "a negative length never parses")
    }

    func testParsesAWellFormedRequest() throws {
        let parsed = try XCTUnwrap(DevBridgeRequest(request("GET /events?token=abc HTTP/1.1\nHost: 127.0.0.1:47800\nOrigin: http://localhost:5173")))
        XCTAssertEqual(parsed.path, "/events")
        XCTAssertEqual(parsed.query["token"], "abc")
        XCTAssertNil(DevBridgeRequest(request("POST /invoke HTTP/1.1\nContent-Length: 10", body: "{}")), "waits for the whole body")
    }

    @MainActor func testHostOriginAndTokenChecks() {
        XCTAssertTrue(DevBridgeServer.isLocalHost("127.0.0.1:47800", port: 47800))
        XCTAssertFalse(DevBridgeServer.isLocalHost("attacker.example:47800", port: 47800), "DNS rebinding keeps the attacker's host name")
        XCTAssertFalse(DevBridgeServer.isLocalHost(nil, port: 47800))
        XCTAssertTrue(DevBridgeServer.isLocalOrigin("http://localhost:5173"))
        XCTAssertFalse(DevBridgeServer.isLocalOrigin("http://localhost.attacker.example"))
        XCTAssertFalse(DevBridgeServer.isLocalOrigin("file://localhost/x"))
        XCTAssertTrue(DevBridgeServer.matches("secret", "secret"))
        XCTAssertFalse(DevBridgeServer.matches("secreT", "secret"))
        XCTAssertFalse(DevBridgeServer.matches(nil, "secret"))
    }
}
