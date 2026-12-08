import XCTest
@testable import Sayzen

final class OAuthErrorTests: XCTestCase {
    func testServerTextNeverReachesOAuthFailures() {
        XCTAssertEqual(OAuth.errorDetail(["error": "invalid refresh token secret-marker", "error_description": "secret-marker"], status: 400), "HTTP 400")
        XCTAssertEqual(OAuth.errorDetail(["error_description": "secret-marker"], status: 502), "HTTP 502")
        XCTAssertEqual(OAuth.errorDetail(["error": 7], status: 401), "HTTP 401")
        XCTAssertEqual(OAuth.errorDetail([:], status: 503), "HTTP 503")
        for code in ["invalid_request", "invalid_client", "invalid_grant", "unauthorized_client", "unsupported_grant_type", "invalid_scope",
                     "invalid_redirect_uri", "invalid_client_metadata", "invalid_software_statement", "unapproved_software_statement",
                     "access_denied", "server_error", "temporarily_unavailable"] {
            XCTAssertEqual(OAuth.errorDetail(["error": code, "error_description": "secret-marker"], status: 400), code)
        }
    }
}
