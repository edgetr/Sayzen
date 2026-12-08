// Formatting shapes, as Sources/Sayzen/FormattingRules.swift stores them and AppBackend.formattingApps lists them.

export type Kind = "email" | "messages" | "code" | "notes";
/** The kinds in the order the screen shows them. */
export const kinds: Kind[] = ["email", "messages", "code", "notes"];

export type AppIdentity = { platform: string; kind: string; value: string };
export type Style = "formal" | "casual" | "lowercase";
type Look = { id: string; name: string; mode: "raw" | "ai"; style: Style; custom_prompt: string; enabled: boolean };
export type PlaceTarget = { kind: "app"; identity: AppIdentity; label: string } | { kind: "site"; host: string; label: string };

/** Everywhere, a kind's look, or the user's choice for one app (or a website kept from older rules). */
export type Rule =
  | Look & { target: { kind: "all_apps" } }
  | Look & { target: { kind: "category"; category: Kind } }
  | Look & { target: PlaceTarget; category: Kind | null; custom: boolean };
export type PlaceRule = Extract<Rule, { custom: boolean }>;
export type BuiltInRule = Exclude<Rule, PlaceRule>;

/** One app on this Mac (or a kept website), with what it is now and the rule the user made for it, if any. */
export type AppRow = {
  key: string; kind: "app" | "site"; identity: AppIdentity | null; host: string | null; name: string; icon_url: string | null;
  category: Kind | null; catalog_category: Kind | null; rule_id: string | null;
};

/** An installed app for the add picker (get_installed_app_options). */
export type InstalledApp = { identity: AppIdentity; name: string; icon_url: string | null; catalog_category: Kind | null };
export type PlaceOptions = { apps: { identity: AppIdentity; name: string; uses: number }[]; sites: { host: string; uses: number }[] };

export const isPlace = (rule: Rule): rule is PlaceRule => rule.target.kind === "app" || rule.target.kind === "site";
export const kindRule = (rules: Rule[] | undefined, kind: Kind) =>
  rules?.find((rule): rule is BuiltInRule => rule.target.kind === "category" && rule.target.category === kind);
