import Foundation

/// The label shown for an agent's retained model. Display only: model identity is never changed here.
enum AgentModelLabel {
    static func display(_ value: String, agent: String) -> String {
        let catalog = AgentModelCatalog(agent: agent)
        let normalized = catalog.normalizedConfiguredModel(value) ?? value
        if let known = catalog.models.first(where: { $0.value.utf8.elementsEqual(normalized.utf8) }) { return known.label }
        return humanized(normalized)
    }

    private static func humanized(_ value: String) -> String {
        let original = AgentModelCatalog.trim(value)
        let bytes = Array(original.utf8)
        var body = original, suffix = ""
        if let bracket = bytes.firstIndex(of: 91) {
            body = String(decoding: bytes[..<bracket], as: UTF8.self)
            var end = bytes.count
            while end > bracket + 1 && bytes[end - 1] == 93 { end -= 1 }
            suffix = AgentModelCatalog.trim(String(decoding: bytes[(bracket + 1)..<end], as: UTF8.self))
        }
        let parts = body.utf8.split { $0 == 45 || $0 == 95 || $0 == 32 }.map { String(decoding: $0, as: UTF8.self) }
        var words: [String] = [], index = 0
        while index < parts.count {
            let part = parts[index], data = Array(part.utf8)
            if data.count == 8 && data.allSatisfy(isDigit) { index += 1; continue }
            if data.map(asciiLowercase) == [103, 112, 116] {
                if index + 1 < parts.count { words.append("GPT-" + parts[index + 1]); index += 2 }
                else { words.append("GPT"); index += 1 }
                continue
            }
            if numeric(part) {
                if let previous = words.last, numeric(previous) { words[words.count - 1] += "." + part }
                else { words.append(part) }
            } else if data.count >= 2 && data[0] == 111 && data.dropFirst().allSatisfy(isDigit) {
                words.append(part)
            } else {
                let scalars = part.unicodeScalars
                if let first = scalars.first {
                    words.append(String(first).uppercased() + String(scalars.dropFirst()))
                }
            }
            index += 1
        }
        var label = words.joined(separator: " ")
        if !suffix.isEmpty { label += " (" + suffix + ")" }
        return label.isEmpty ? original : label
    }

    private static func isDigit(_ value: UInt8) -> Bool { (48...57).contains(value) }
    private static func numeric(_ value: String) -> Bool { !value.isEmpty && value.utf8.allSatisfy { isDigit($0) || $0 == 46 } }
    private static func asciiLowercase(_ value: UInt8) -> UInt8 { (65...90).contains(value) ? value + 32 : value }
}
