import XCTest
@testable import Sayzen

final class TextInputDetectionTests: XCTestCase {
    private typealias Traits = TextInputDetection.Traits

    func testTextRolesAndEditableContentAcceptTextAndOthersDoNot() {
        for traits in [Traits(role: "AXTextField"), Traits(role: "AXTextArea"), Traits(role: "AXTextField", subrole: "AXSearchField"),
                       Traits(role: "AXGroup", valueSettable: true, hasSelectedTextRange: true),
                       Traits(role: "AXGroup", hasSelectedTextRange: true, hasEditableAncestor: true)] {
            XCTAssertTrue(TextInputDetection.acceptsText(traits), "\(traits)")
        }
        for traits in [Traits(role: "AXWebArea", hasSelectedTextRange: true), Traits(role: "AXStaticText", hasSelectedTextRange: true),
                       Traits(role: "AXSlider", valueSettable: true), Traits(role: "AXButton"), Traits()] {
            XCTAssertFalse(TextInputDetection.acceptsText(traits), "\(traits)")
        }
    }

    func testPasswordFieldsNeverAcceptDictation() {
        XCTAssertFalse(TextInputDetection.acceptsText(Traits(role: "AXTextField", subrole: "AXSecureTextField", valueSettable: true, hasSelectedTextRange: true)))
        XCTAssertFalse(TextInputDetection.acceptsText(Traits(role: "AXSecureTextField", valueSettable: true, hasSelectedTextRange: true)))
        XCTAssertEqual(TextInputDetection.verdict(Traits(role: "AXWebArea", subrole: "AXSecureTextField")), .notText)
    }

    func testUndescribedFocusIsUnknownNotNonText() {
        // An Electron or Chromium app before it builds its accessibility tree: paste and keep the text on the clipboard.
        XCTAssertEqual(TextInputDetection.verdict(Traits(role: "AXWebArea")), .unknown)
        XCTAssertEqual(TextInputDetection.verdict(Traits()), .unknown)
        XCTAssertEqual(TextInputDetection.verdict(Traits(role: "AXButton")), .notText)
        XCTAssertEqual(TextInputDetection.verdict(Traits(role: "AXTextArea")), .text)
    }
}
