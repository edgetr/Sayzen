import { RiAddLine, RiPencilLine } from "@remixicon/react";
import { useCallback, useEffect, useState, type ReactNode } from "react";
import { useNavigation } from "@/app/navigation";
import { useTranslation } from "react-i18next";
import { invoke } from "@/lib/bridge";
import { useNative } from "@/lib/useNative";
import { Button, Card, LoadError, PageHeader } from "@/ui";
import { LabelButton, ListHeader, useFailure } from "@/screens/library-shared";
import { AppDialog } from "./AppDialog";
import { AppIcon } from "./Kinds";
import { LookDialog } from "./LookDialog";
import { StylePicker, fromLook, lookOf, type Look } from "./StylePicker";
import { isPlace, kindRule, kinds, type AppRow, type BuiltInRule, type Kind, type Rule } from "./model";

export default function Formatting() {
  const { t } = useTranslation("formatting");
  const fail = useFailure({ built_in: t("errors.built_in"), conflict: t("errors.conflict") });
  const { data: rules, error: rulesError, reload: reloadRules, setData } = useNative<Rule[]>("get_formatting_rules");
  const { data: apps, error: appsError, reload: reloadApps } = useNative<AppRow[]>("get_formatting_apps");
  const [editingApp, setEditingApp] = useState<AppRow | "new" | null>(null);
  const [editingLook, setEditingLook] = useState<BuiltInRule | null>(null);
  const closeApp = useCallback(() => setEditingApp(null), []);
  // formatting/new (the palette's Add a formatting rule) opens the add dialog once, then the plain screen stays.
  const { section, go } = useNavigation();
  useEffect(() => { if (section === "new") { setEditingApp("new"); go("formatting"); } }, [section, go]);
  const closeLook = useCallback(() => setEditingLook(null), []);
  const reload = useCallback(() => { reloadRules(); reloadApps(); }, [reloadRules, reloadApps]);

  const everywhere = rules?.find((rule): rule is BuiltInRule => rule.target.kind === "all_apps");
  const custom = new Set((rules ?? []).filter(isPlace).filter(rule => rule.custom).map(rule => rule.id));

  /** Everywhere's style tiles save right away, showing the change before the engine answers. */
  const setLook = (rule: BuiltInRule, look: Look) => {
    const next = { ...rule, ...fromLook(look, rule.style), enabled: true, custom_prompt: look === "raw" ? "" : rule.custom_prompt } as BuiltInRule;
    setData(current => current?.map(item => item.id === rule.id ? next : item));
    const { id, ...draft } = next;
    return invoke("edit_formatting_rule", { id, draft }).then(reloadRules, error => { reloadRules(); fail(error); });
  };

  // Either half missing leaves the screen without its sections: say so, and ask for both again.
  const failure = (!rules && rulesError) || (!apps && appsError) || undefined;

  const group = (kind: Kind | null) => (apps ?? []).filter(app => app.category === kind);
  const others = group(null);

  return (
    <div>
      <PageHeader
        label={apps ? t("count", { count: apps.length }) : undefined}
        title={t("title")}
        actions={<Button variant="primary" icon={<RiAddLine size={18} />} onClick={() => setEditingApp("new")}>{t("add")}</Button>}
      />

      {failure && <div className="mb-12"><LoadError error={failure} onRetry={reload} /></div>}
      {everywhere && (
        <section className="mb-12" aria-labelledby="everywhere-heading">
          <ListHeader label={<span id="everywhere-heading">{t("everywhere.label")}</span>}>
            <LabelButton icon={everywhere.custom_prompt ? <RiPencilLine size={15} /> : <RiAddLine size={15} />} onClick={() => setEditingLook(everywhere)}>{everywhere.custom_prompt ? t("everywhere.edit_instructions") : t("everywhere.add_instructions")}</LabelButton>
          </ListHeader>
          <div className="pt-5"><StylePicker name="everywhere-style" value={everywhere.enabled ? lookOf(everywhere) : "raw"} onChange={look => setLook(everywhere, look)} /></div>
          {everywhere.custom_prompt && everywhere.mode === "ai" && (
            <Card className="mt-4 !p-4">
              <div className="sz-label mb-1.5">{t("dialog.instructions")}</div>
              <p className="text-[14px] whitespace-pre-line text-ink-2" data-selectable>{everywhere.custom_prompt}</p>
            </Card>
          )}
        </section>
      )}

      {rules && apps && kinds.map(kind => {
        const rule = kindRule(rules, kind);
        return (
          <KindSection key={kind} id={kind} label={t(`kinds.${kind}.label`)} apps={group(kind)} custom={custom} onOpen={setEditingApp}
            empty={t("kinds.none_here")}
            status={rule && <>
              <span className="sz-label !text-muted">{rule.enabled ? t(`looks.${lookOf(rule)}.label`) : t("kinds.off")}</span>
              <LabelButton onClick={() => setEditingLook(rule)}>{t("kinds.edit")}</LabelButton>
            </>}
          />
        );
      })}
      {others.length > 0 && (
        <KindSection id="other" label={t("kinds.other.label")} apps={others} custom={custom} onOpen={setEditingApp} />
      )}

      <AppDialog app={editingApp} apps={apps ?? []} rules={rules ?? []} onClose={closeApp} onSaved={reload} />
      <LookDialog rule={editingLook} onClose={closeLook} onSaved={reload} />
    </div>
  );
}

/** One kind of app: its look on the right, then its apps, each opening its own formatting. */
function KindSection({ id, label, apps, custom, onOpen, status, empty }: {
  id: string; label: string; apps: AppRow[]; custom: Set<string>; onOpen: (app: AppRow) => void; status?: ReactNode; empty?: string;
}) {
  const { t } = useTranslation("formatting");
  return (
    <section className="mb-9" aria-labelledby={`kind-${id}`}>
      <ListHeader label={<span id={`kind-${id}`}>{label}</span>}>{status}</ListHeader>
      {apps.length === 0 ? (
        <p className="pt-4 text-[14px] text-faint">{empty}</p>
      ) : (
        <ul className="-mx-2 grid grid-cols-2 gap-x-4 pt-2 xl:grid-cols-3">
          {apps.map(app => (
            <li key={app.key}>
              <button type="button" onClick={() => onOpen(app)} aria-label={t("app.open", { name: app.name })}
                className="flex h-11 w-full items-center gap-3 rounded-[8px] px-2 text-left transition-colors duration-150 hover:bg-tint">
                <AppIcon src={app.icon_url} name={app.name} site={app.kind === "site"} size={36} />
                {/* An app with a style of its own says so right beside its name. */}
                <span className="min-w-0 truncate text-[15px] font-medium text-ink">{app.name}</span>
                {app.rule_id && custom.has(app.rule_id) && <span className="sz-label shrink-0">{t("app.own")}</span>}
              </button>
            </li>
          ))}
        </ul>
      )}
    </section>
  );
}
