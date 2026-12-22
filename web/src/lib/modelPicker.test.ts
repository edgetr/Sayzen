import { expect, test } from "vitest";
import { modelGroups, type Catalog } from "./modelPicker";

const choice = (value: string, label: string, model_id = value) => ({ value, label, model_id });
const catalog: Catalog = {
  featured: [choice("latest:fable", "Fable 5.2", "claude-fable-5-2"), choice("latest:opus", "Opus 5.6", "claude-opus-5-6")],
  legacy: [choice("claude-fable-5-1", "Fable 5.1"), choice("claude-opus-5-5", "Opus 5.5")],
  allows_custom: false, selected: "latest:opus", fetched_at: null,
};
const labels = (selected: string, from: Catalog | undefined = catalog) => {
  const { shown, older } = modelGroups(from, selected);
  return [shown.map(item => item.label), older.map(item => item.label)];
};

test("the newest of each family show, the older ones wait behind See more", () => {
  expect(labels("latest:opus")).toEqual([["Fable 5.2", "Opus 5.6"], ["Fable 5.1", "Opus 5.5"]]);
});

test("a chosen older model stays in sight, once", () => {
  expect(labels("claude-opus-5-5")).toEqual([["Fable 5.2", "Opus 5.6", "Opus 5.5"], ["Fable 5.1"]]);
});

test("a chosen model the list no longer has stays too, by its name where the engine knows it", () => {
  expect(labels("claude-opus-4-1")).toEqual([["Fable 5.2", "Opus 5.6", "claude-opus-4-1"], ["Fable 5.1", "Opus 5.5"]]);
  expect(labels("vendor/model", { ...catalog, legacy: [], selected: "vendor/model", selected_label: "Vendor: Model" })).toEqual([["Fable 5.2", "Opus 5.6", "Vendor: Model"], []]);
});

test("nothing is listed before the engine answers", () => {
  expect(modelGroups(undefined, "latest:opus")).toEqual({ shown: [], older: [] });
});
