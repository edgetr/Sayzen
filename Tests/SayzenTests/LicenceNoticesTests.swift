import XCTest
@testable import Sayzen

final class LicenceNoticesTests: XCTestCase {
    func testReadsBundledDocumentsFromResourceRoot() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-notices-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        try "Notice body\n".write(to: folder.appendingPathComponent("NOTICE"), atomically: true, encoding: .utf8)
        try "Apache body\n".write(to: folder.appendingPathComponent("LICENSE"), atomically: true, encoding: .utf8)
        try "Third-party body\n".write(to: folder.appendingPathComponent("THIRD_PARTY_NOTICES.md"), atomically: true, encoding: .utf8)

        let notice = try LicenceNotices.read("notice", resourceRoot: folder, sourceRoot: nil)
        XCTAssertEqual(notice, LicenceNotices.Loaded(document: .notice, filename: "NOTICE", text: "Notice body\n"))

        let license = try LicenceNotices.read("license", resourceRoot: folder, sourceRoot: nil)
        XCTAssertEqual(license, LicenceNotices.Loaded(document: .license, filename: "LICENSE", text: "Apache body\n"))

        let thirdParty = try LicenceNotices.read("third_party", resourceRoot: folder, sourceRoot: nil)
        XCTAssertEqual(thirdParty, LicenceNotices.Loaded(document: .thirdParty, filename: "THIRD_PARTY_NOTICES.md", text: "Third-party body\n"))
    }

    func testRejectsUnknownAndPathTraversalDocuments() {
        for bad in [nil, "", "../Info.plist", "/etc/passwd", "LICENSE", "README.md"] {
            XCTAssertThrowsError(try LicenceNotices.read(bad, resourceRoot: nil, sourceRoot: nil)) { error in
                XCTAssertEqual((error as? LocalCommandError)?.code, "invalid_document")
            }
        }
    }

    func testMissingBundledFileThrowsNotFound() {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-notices-empty-\(UUID().uuidString)", isDirectory: true)
        XCTAssertThrowsError(try LicenceNotices.read("license", resourceRoot: empty, sourceRoot: nil)) { error in
            XCTAssertEqual((error as? LocalCommandError)?.code, "not_found")
        }
    }

    func testRepositoryShipsAllThreeNotices() throws {
        let license = try LicenceNotices.read("license", resourceRoot: nil, sourceRoot: LicenceNotices.defaultSourceRoot)
        XCTAssertTrue(license.text.contains("Apache License"))

        let notice = try LicenceNotices.read("notice", resourceRoot: nil, sourceRoot: LicenceNotices.defaultSourceRoot)
        XCTAssertTrue(notice.text.contains("Sayzen"))

        let thirdParty = try LicenceNotices.read("third_party", resourceRoot: nil, sourceRoot: LicenceNotices.defaultSourceRoot)
        XCTAssertTrue(thirdParty.text.contains("Third-party notices"))
    }
}
