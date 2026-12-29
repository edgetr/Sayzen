import type { FollowUp } from "./checklist";

// Only the visible label of each open box. Keep positions so identical tasks stay separate.
export function copyChoices(items: FollowUp[]) {
  return items.filter(item => !item.done).map(({ index, text }) => ({
    index, text: text.replace(/\r\n|[\r\n\u0085\u2028\u2029]/g, " ").replace(/^ +|(?<! ) +$/g, ""),
  }));
}

export function followUpText(labels: string[]) {
  if (!labels.length || labels.length > 100) return { error: "follow.count_limit" } as const;
  if (labels.some(label => !label.trim() || /[\x00-\x1f\x7f-\x9f\u2028\u2029\ud800-\udfff]/u.test(label))) {
    return { error: "follow.invalid" } as const;
  }
  const text = ["Follow-ups from Sayzen", ...labels.map(label => "- [ ] " + label)].join("\n");
  if (new TextEncoder().encode(text).length > 32_768) return { error: "follow.size_limit" } as const;
  return { text } as const;
}
