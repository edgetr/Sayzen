import XCTest
@testable import Sayzen

final class BrowsersTests: XCTestCase {
    func testTheScriptingDialectComesFromTheBrowsersDictionary() {
        XCTAssertEqual(Browsers.dialect(sdef: #"<class name="tab"/><property name="current tab"/><command name="do JavaScript"/>"#), .safari)
        XCTAssertEqual(Browsers.dialect(sdef: #"<class name="tab"/><property name="active tab"/><command name="execute"/>"#), .chromium)
        XCTAssertEqual(Browsers.dialect(sdef: #"<command name="open"/>"#), .none)
    }

    func testTheContextNamesTheDefaultBrowserFirstAndHowToScriptIt() {
        let context = Browsers.context([.init(name: "Aside", bundleID: "at.studio.AsideBrowser", dialect: .chromium, isDefault: true),
                                        .init(name: "Safari", bundleID: "com.apple.Safari", dialect: .safari, isDefault: false),
                                        .init(name: "Zen", bundleID: "app.zen-browser.zen", dialect: .none, isDefault: false)])
        XCTAssertTrue(context.hasPrefix("Browsers on this Mac: Aside (default, Chrome-style AppleScript); Safari (Safari-style AppleScript); Zen (not scriptable)."))
        XCTAssertTrue(context.contains("never assume Safari"))
        XCTAssertEqual(Browsers.context([]), "")
    }
}
