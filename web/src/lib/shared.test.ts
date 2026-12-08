// The pages' side of keeping a shared note's copy (shared.tsx): run with `npm run test:convex`.
import { expect, test } from "vitest";
import { copyIsBehind, type SharedLink } from "./shared";

const link: SharedLink = { id: "jd7", role: "viewer", account: "user_1", deployment: "https://x.convex.cloud", version: 4, revision: 1, owner_name: null, owner_email: null, linked_at: 1 };
const listed = { version: 4, revision: 1, title: "Review", role: "viewer" as const };

test("a copy follows its shared note's text, title, role, and details such as a meeting's transcript", () => {
  expect(copyIsBehind({ title: "Review", shared: link }, listed)).toBe(false);
  expect(copyIsBehind({ title: "Review", shared: link }, { ...listed, version: 5 })).toBe(true);
  expect(copyIsBehind({ title: "Old", shared: link }, listed)).toBe(true);
  expect(copyIsBehind({ title: "Review", shared: link }, { ...listed, role: "editor" })).toBe(true);
  // The owner included (or took out) the transcript: the text's version is the same, only the revision moved.
  expect(copyIsBehind({ title: "Review", shared: link }, { ...listed, revision: 2 })).toBe(true);
  // A copy linked before revisions existed counts as revision 0.
  expect(copyIsBehind({ title: "Review", shared: { ...link, revision: undefined } }, { ...listed, revision: 1 })).toBe(true);
  expect(copyIsBehind({ title: "Review", shared: { ...link, revision: undefined } }, { ...listed, revision: 0 })).toBe(false);
});
