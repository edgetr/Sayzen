// What a note's Markdown keeps on its way through the editor (sharedText.ts): run with `npm run test:convex`.
import { expect, test } from "vitest";
import { losesContent } from "./sharedText";

test("a picture's address dropped on the way counts as lost, even when its words stay", () => {
  // What the editor wrote back for a picture it can't hold: its words, without the address.
  expect(losesContent("The ![Critical chart](https://example.com/chart.png) is below.", "The Critical chart is below.")).toBe(true);
  // The address itself is checked, not only its words: here every word survives elsewhere, the address doesn't.
  expect(losesContent("![chart](https://example.com/chart.png) from https example com, chart png", "chart from https example com, chart png")).toBe(true);
  // A link that keeps its address, or a bare address turned into a link, loses nothing.
  expect(losesContent("See [the chart](https://example.com/chart.png).", "See [the chart](https://example.com/chart.png).")).toBe(false);
  expect(losesContent("At https://example.com/raw.", "At [https://example.com/raw](https://example.com/raw).")).toBe(false);
  // Words still count: one missing is lost.
  expect(losesContent("one two two", "one two")).toBe(true);
  expect(losesContent("- one\n* two", "- one\n- two")).toBe(false);
});
