import { expect, test } from "vitest";
import { folderName } from "./paths";

test("a folder's name is its last part on the Mac and on Windows", () => {
  expect(folderName("/Users/a/Developer/site")).toBe("site");
  expect(folderName("/Users/a/Developer/site/")).toBe("site");
  expect(folderName("C:\\Users\\a\\source\\repos\\site")).toBe("site");
  expect(folderName("C:\\Users\\a\\site\\")).toBe("site");
  expect(folderName("")).toBe("");
  expect(folderName(undefined)).toBe("");
});
