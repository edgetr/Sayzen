import { expect, test } from "vitest";
import { checklist, followUpSearch, matchesTarget, meetingChecklist } from "./checklist";

test("keeps explicit owner, dates and mixed languages as written, under any heading", () => {
  const items = meetingChecklist("## 次のステップ\r\n\r\n- [ ] **İpek**: Görüş (by Friday)\r\n- [x] 明日のデモ\r\n- [ ] Review [notes](https://example.com)");
  expect(items).toEqual([
    { index: 0, done: false, text: "İpek: Görüş (by Friday)" },
    { index: 1, done: true, text: "明日のデモ" },
    { index: 2, done: false, text: "Review notes" },
  ]);
  expect(followUpSearch("pilot gorus Ipek")("Pilot", items[0]!)).toBe(true);
  expect(followUpSearch("明日")("Pilot", items[1]!)).toBe(true);
  expect(followUpSearch("Friday")("Pilot", items[2]!)).toBe(false);
});

test("only actual checkboxes count, with nested items in document order", () => {
  expect(meetingChecklist([
    "## Action items", "", "Please follow up tomorrow.", "- Jane: call back", "",
    "```", "- [ ] Example", "```", "", "> - [ ] Quoted", "",
    "- [X] Parent", "  - [ ] Child", "- [ ] Child",
  ].join("\n")).map(({ text, done }) => [text, done])).toEqual([["Parent", true], ["Child", false], ["Child", false]]);
  expect(meetingChecklist("Writing the notes…")).toEqual([]);
  expect(meetingChecklist("## Action items\n\n- [ ]")).toEqual([]);
});

test("identical words keep distinct locations, including after a blank box", () => {
  const task = { type: "taskItem", content: [{ type: "paragraph", content: [{ type: "text", text: "Duplicate" }] }] };
  const doc = { type: "doc", content: [{ type: "taskItem" }, task, task] };
  const items = checklist(doc);
  expect(items.map(item => item.index)).toEqual([1, 2]);
  const second = items[1]!;
  expect(matchesTarget(doc, second)).toBe(true);
  expect(matchesTarget({ content: doc.content.slice(1) }, second)).toBe(false);
  expect(matchesTarget({ content: [...doc.content.slice(0, 2), { ...task, attrs: { checked: true } }] }, second)).toBe(false);
  expect(matchesTarget(doc, { ...second, text: "Changed" })).toBe(false);
});
