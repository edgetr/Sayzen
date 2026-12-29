import { expect, test } from "vitest";
import { checklist, meetingChecklist } from "./checklist";
import { copyChoices, followUpText } from "./followUpText";

test("exports only visible open labels in document order, with LF and no final newline", () => {
  const items = meetingChecklist([
    "## Private", "", "Prose", "", "- [ ] **Mira**: Send the draft by Friday", "- [x] Complete",
    "- [ ] İpek: Gözden geçir 👋", "- [ ] [Confirm](https://example.com/private) A & B < v2",
    "", "> - [ ] Example",
  ].join("\r\n"), "copy");
  const labels = copyChoices(items).map(item => item.text);
  expect(followUpText(labels).text).toBe("Follow-ups from Sayzen\n- [ ] Mira: Send the draft by Friday\n- [ ] İpek: Gözden geçir 👋\n- [ ] Confirm A & B < v2");
});

test("keeps literal markup, repeats, combining marks and internal spaces, flattening line breaks", () => {
  const label = "@Petal  <b>cafe\u0301\ufeff</b>\u00a0";
  const doc = { type: "taskItem", content: [{ type: "paragraph", content: [{ type: "text", text: "\u00a0" + label }] }] };
  expect(checklist(doc)[0]?.text).toBe(label.trim());
  expect(checklist(doc, "copy")[0]?.text).toBe("\u00a0" + label);
  const tasks = copyChoices([
    { index: 1, text: "  " + label + "   ", done: false },
    { index: 3, text: label, done: false },
    { index: 4, text: "one\r\ntwo\nthree\rfour\u2028five\u2029six\u0085seven", done: false },
  ]);
  expect(tasks.map(item => item.index)).toEqual([1, 3, 4]);
  expect(followUpText(tasks.map(item => item.text)).text)
    .toBe(`Follow-ups from Sayzen\n- [ ] ${label}\n- [ ] ${label}\n- [ ] one two three four five six seven`);
  const multiline = copyChoices(meetingChecklist("- [ ] Review\n  the draft  \n  with Mira"));
  expect(multiline[0]?.text).toBe("Review the draft with Mira");
});

test("rejects the whole invalid selection and counts bytes, including header and markers", () => {
  for (const label of ["", " ", "\u00a0", "\ufeff", "\u00a0\ufeff", " \u2003", "a\tb", "a\0b", "a\u007fb", "a\u009fb", "a\n- [x] b", "a\u2028b", "a\ud800"]) {
    expect(followUpText(["ok", label]).text).toBeUndefined();
  }
  expect(followUpText([]).text).toBeUndefined();
  expect(followUpText(Array(100).fill("a")).text?.split("\n")).toHaveLength(101);
  expect(followUpText(Array(101).fill("a")).text).toBeUndefined();
  const full = "a".repeat(32768 - "Follow-ups from Sayzen\n- [ ] ".length - 4) + "👋";
  expect(followUpText([full]).text).toBe("Follow-ups from Sayzen\n- [ ] " + full);
  expect(followUpText([full + "b"]).text).toBeUndefined();
});
