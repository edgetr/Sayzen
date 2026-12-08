// The island's Markdown helpers (src/overlay/markdown-text.ts). Run: node --test dev/markdown-text.test.ts
import { test } from "node:test";
import assert from "node:assert/strict";
import { acceptWindowsPaths, findPaths, linkTarget, pathName, settled } from "../src/overlay/markdown-text.ts";

test("web links open only over http(s)", () => {
  assert.deepEqual(linkTarget("https://example.com/a?b=1"), { kind: "web", url: "https://example.com/a?b=1" });
  assert.deepEqual(linkTarget("HTTP://example.com"), { kind: "web", url: "http://example.com/" });
  for (const href of ["javascript:alert(1)", "JaVaScRiPt:alert(1)", "data:text/html,x", "mailto:a@b.c", "#fn-1", "notes.md", "src/app.ts", "//evil.example/x", "vbscript:x", "", "x-apple.systempreferences:com.apple"]) {
    assert.equal(linkTarget(href), null, href);
  }
});

test("file links reveal the file, without a line number", () => {
  assert.deepEqual(linkTarget("/Users/me/Desktop/desktop-organization.json"), { kind: "path", path: "/Users/me/Desktop/desktop-organization.json" });
  assert.deepEqual(linkTarget("/Users/me/code/app.ts:12:3"), { kind: "path", path: "/Users/me/code/app.ts" });
  assert.deepEqual(linkTarget("/Users/me/code/app.ts#L12-L20"), { kind: "path", path: "/Users/me/code/app.ts" });
  assert.deepEqual(linkTarget("~/Documents"), { kind: "path", path: "~/Documents" });
  assert.deepEqual(linkTarget("/Applications"), { kind: "path", path: "/Applications" });
  // Markdown percent-encodes spaces and non-ASCII letters in an address.
  assert.deepEqual(linkTarget("/Users/me/Masa%C3%BCst%C3%BC/Yeni%20klas%C3%B6r"), { kind: "path", path: "/Users/me/Masaüstü/Yeni klasör" });
  assert.deepEqual(linkTarget("file:///Users/me/a%20b.txt"), { kind: "path", path: "/Users/me/a b.txt" });
  assert.equal(linkTarget("file://server/share/x"), null);
});

test("paths in running text are found, sentence punctuation left out", () => {
  assert.deepEqual(findPaths("Saved to /Users/me/Desktop/log.json."), [{ text: "Saved to " }, { path: "/Users/me/Desktop/log.json" }, { text: "." }]);
  assert.deepEqual(findPaths("Moved it (see ~/Documents/sdp2), done"), [{ text: "Moved it (see " },{ path: "~/Documents/sdp2" }, { text: "), done" }]);
  assert.deepEqual(findPaths("Ankara’ya /Users/ege/Masaüstü/notlar.txt: tamam"), [{ text: "Ankara’ya " }, { path: "/Users/ege/Masaüstü/notlar.txt" }, { text: ": tamam" }]);
  for (const text of ["and/or", "40 km/s", "a / b", "10.0.0.0/24", "/s", "see https://example.com/a/b", "~ /x"]) {
    assert.deepEqual(findPaths(text), [{ text }], text);
  }
});

test("a path shows by its name", () => {
  assert.equal(pathName("/Users/me/Desktop/desktop-organization.json"), "desktop-organization.json");
  assert.equal(pathName("/Users/me/Projects/"), "Projects");
  assert.equal(pathName("/Users/me/code/app.ts:12"), "app.ts");
  assert.equal(pathName("~/Documents"), "Documents");
});

test("a streaming answer holds back only what could still change", () => {
  // Finished text is never touched.
  assert.equal(settled("Done. **Bold** and `code`."), "Done. **Bold** and `code`.");
  // An unclosed marker stays as typed until it closes.
  assert.equal(settled("It is **bo"), "It is **bo");
  // A lone marker on the last line waits for its text, so a paragraph never flashes into a heading.
  assert.equal(settled("Here you go:\n-"), "Here you go:");
  assert.equal(settled("Here you go:\n---"), "Here you go:");
  assert.equal(settled("Steps:\n1."), "Steps:");
  assert.equal(settled("Steps:\n12"), "Steps:");
  assert.equal(settled("Code:\n```"), "Code:");
  assert.equal(settled("Intro\n##"), "Intro");
  assert.equal(settled("- one\n- "), "- one");
  assert.equal(settled("- one\n- tw"), "- one\n- tw");
  assert.equal(settled("Code:\n```swift\nlet a"), "Code:\n```swift\nlet a");
  // A link shows once its address is complete.
  assert.equal(settled("Read the [move"), "Read the ");
  assert.equal(settled("Read the [move log]"), "Read the ");
  assert.equal(settled("Read the [move log](/Users/me/De"), "Read the ");
  assert.equal(settled("Read the [move log](/Users/me/Desktop/log.json)"), "Read the [move log](/Users/me/Desktop/log.json)");
  assert.equal(settled("See [1] and more"), "See [1] and more");
  // A path waits until it is whole, so its name doesn't change with every token.
  assert.equal(settled("Saved to /Users/me/Desk"), "Saved to ");
  assert.equal(settled("Saved to /Users/me/Desktop/log.json and"), "Saved to /Users/me/Desktop/log.json and");
});

test("on Windows, drive paths are files too; on the Mac they stay text", () => {
  assert.equal(linkTarget("C:\\Users\\me\\notes.txt"), null);
  assert.deepEqual(findPaths("see C:\\Users\\me\\notes.txt"), [{ text: "see C:\\Users\\me\\notes.txt" }]);
  acceptWindowsPaths(true);
  try {
    assert.deepEqual(linkTarget("C:\\Users\\me\\code\\app.ts:12:3"), { kind: "path", path: "C:\\Users\\me\\code\\app.ts" });
    assert.deepEqual(linkTarget("file:///C:/Users/me/My%20Notes.txt"), { kind: "path", path: "C:/Users/me/My Notes.txt" });
    assert.deepEqual(findPaths("Saved to C:\\Users\\me\\Desktop\\plan.md."), [{ text: "Saved to " }, { path: "C:\\Users\\me\\Desktop\\plan.md" }, { text: "." }]);
    assert.deepEqual(findPaths("one part C:\\x is not enough"), [{ text: "one part C:\\x is not enough" }]);
    assert.equal(pathName("D:/work/sayzen/README.md"), "README.md");
    assert.equal(pathName("C:\\Users\\me\\Desktop"), "Desktop");
    assert.equal(settled("Look in C:\\Users\\me\\Docu"), "Look in ");
    // Mac paths still work on Windows (an agent's worktree under ~/.sayzen, say).
    assert.deepEqual(linkTarget("~/Documents"), { kind: "path", path: "~/Documents" });
  } finally { acceptWindowsPaths(false); }
});
