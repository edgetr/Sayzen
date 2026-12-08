// Prints FormattingPrompt.system for every layout, for formatting.rs's test. From the repository root:
// swiftc -parse-as-library -o /tmp/formatting-prompts Sources/Sayzen/FormattingPrompt.swift windows/src/engine/providers/testdata/formatting-prompts.swift
// /tmp/formatting-prompts > windows/src/engine/providers/testdata/formatting-prompts.txt
enum FormattingCategory: String, CaseIterable { case email, messages, code, notes }

@main struct FormattingPrompts {
    static func main() {
        var cases: [(String, FormattingCategory?, Bool, String)] = [("formal", nil, false, ""), ("lowercase", nil, false, "Always say hi.")]
        for category in FormattingCategory.allCases {
            cases.append(("casual", category, false, ""))
            cases.append(("formal", category, true, ""))
        }
        for (style, category, markdown, custom) in cases {
            print("=== \(style) \(category?.rawValue ?? "everywhere") \(markdown)" + (custom.isEmpty ? "" : " " + custom))
            print(FormattingPrompt.system(style: style, category: category, markdown: markdown, custom: custom))
        }
    }
}
