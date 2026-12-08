import Foundation
import XCTest

/// Tests run unoptimized, so they can't see what optimized (release) builds do. Passing a CharacterSet's `contains`
/// as a function (`contains(where: CharacterSet.letters.contains)`) was miscompiled in release builds: it answered
/// false, every project name was refused and the Dictionary found no projects in the shipped app. The engine writes
/// such checks as closures; this keeps it that way.
final class OptimizedBuildPatternTests: XCTestCase {
    func testCharacterSetMembershipIsNeverPassedAsAFunction() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Sayzen", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)
        let pattern = try NSRegularExpression(pattern: #"(CharacterSet\.[A-Za-z]+|\.(letters|decimalDigits|whitespaces|whitespacesAndNewlines|controlCharacters|uppercaseLetters|lowercaseLetters|alphanumerics|punctuationCharacters|newlines)|\ballowed)\.contains\s*[),]"#)
        var found: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let line = String(line)
                if pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil { found.append("\(file.lastPathComponent):\(index + 1)") }
            }
        }
        XCTAssertEqual(found, [], "write these as closures: contains(where: { CharacterSet.letters.contains($0) })")
    }
}
