# Built-in tool validation

A dated record from 2026-10-21, not current rules; see AGENTS.md.

Validated 2026-10-21 on this Mac. `swift test --filter BuiltinToolsTests` passed 14 deterministic tests; the separately enabled live search smoke passed once.

- Reproduced the arithmetic truncation defect before fixing it: a 1,002-character expression with a valid prefix returned `1` instead of rejecting the input. Input now rejects over 1,000 UTF-8 bytes and nesting over 64 levels. Precedence, unary signs, malformed expressions, and division by zero are tested.
- File tools read actual temporary UTF-8 files, reject binary/oversized/directory inputs, find at most 50 matches, and check cancellation before access and during background work. No file/app opening was invoked by tests. Application-opening code now awaits NSWorkspace's actual completion.
- Search parsing supports either attribute order, single/double quotes, redirect URLs, snippets, entity decoding, deduplication, and public HTTPS URLs. Cancellation while reading a source stops subsequent reads. Failed pages have an explicit read error rather than invented text.
- One public query, `Swift programming language official documentation`, reached DuckDuckGo's HTML service and returned five actual results, including Swift and Apple documentation. This smoke reused its captured response for tool formatting without extra page reads. The smoke writes its captured response to `.build/public-search-smoke/`. Routine test runs skip this network smoke unless `SAYZEN_PUBLIC_WEB_SMOKE=1` is set.
- Clipboard tests used uniquely named pasteboards only. History ignores the clipboard's initial contents, records changed text/file URLs/images since app start, expires prior-day entries, and holds at most 50 entries in memory. Tests verified actual PNG dimensions and decodable ImageIO JPEG thumbnails, text search, and a JSON response below 100 KB. Text returned per entry is capped at 8,000 characters; previews are 128 pixels and at most three are included per response. Images over 5 MB retain dimensions and metadata without generating a preview. No file contents or full clipboard image are persisted.
- Timezone tests used a fixed instant and confirmed UTC, Europe/Istanbul (+03:00), and America/New_York (-04:00) agree on that instant. Unknown zones and more than ten requested zones reject.

These tests do not validate physical global shortcut delivery, real microphone capture, an actual native app/file launch, or an Anthropic request.
