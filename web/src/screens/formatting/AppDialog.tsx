import { useEffect, useMemo, useState, type FormEvent } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { Button, Dialog, SearchField, Toggle, cx, useConfirm, useToast } from "@/ui";
import { FieldGroup, matches } from "@/screens/library-shared";
import { Instructions } from "./LookDialog";
import { AppIcon, KindPicker } from "./Kinds";
import { StylePicker, fromLook, lookOf, type Look } from "./StylePicker";
import { isPlace, kindRule, type AppRow, type InstalledApp, type Kind, type PlaceOptions, type PlaceRule, type PlaceTarget, type Rule } from "./model";

type Picked = { key: string; target: PlaceTarget; name: string; icon_url: string | null; site: boolean; catalog: Kind | null };

const appKey = (bundleID: string) => `app:${bundleID}`;
const fromRow = (row: AppRow): Picked => ({
  key: row.key, name: row.name, icon_url: row.icon_url, site: row.kind === "site", catalog: row.catalog_category,
  target: row.kind === "site" ? { kind: "site", host: row.host ?? "", label: row.name } : { kind: "app", identity: row.identity!, label: row.name },
});

/** One app's formatting: what it is and, if wanted, its own style. With `app` "new" it first asks which app. */
export function AppDialog({ app, apps, rules, onClose, onSaved }: {
  app: AppRow | "new" | null; apps: AppRow[]; rules: Rule[]; onClose: () => void; onSaved: () => void;
}) {
  const { t } = useTranslation("formatting");
  const { t: tApp } = useTranslation("app");
  const [picked, setPicked] = useState<Picked | null>(null);
  const [kind, setKind] = useState<Kind | null | undefined>(undefined);
  const [custom, setCustom] = useState(false);
  const [look, setLook] = useState<Look>("formal");
  const [prompt, setPrompt] = useState("");
  const [query, setQuery] = useState("");
  const [installed, setInstalled] = useState<InstalledApp[]>([]);
  const [recent, setRecent] = useState<string[]>([]);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  const ruleFor = (key: string) => rules.filter(isPlace).find(rule =>
    rule.target.kind === "app" ? appKey(rule.target.identity.value) === key : `site:${rule.target.host}` === key);
  const rule: PlaceRule | undefined = picked ? ruleFor(picked.key) : undefined;

  /** Starts from what the app is now: its rule if the user made one, otherwise the catalog's kind. */
  const choose = (next: Picked | null) => {
    setPicked(next); setError(null);
    const existing = next ? ruleFor(next.key) : undefined;
    const row = next ? apps.find(item => item.key === next.key) : undefined;
    setKind(existing ? existing.category : row ? row.category : next?.catalog ?? undefined);
    setCustom(existing?.custom ?? false);
    const current = row ? row.category : next?.catalog ?? null;
    const base: Rule | undefined = existing ?? (current ? kindRule(rules, current) : undefined) ?? rules.find(item => item.target.kind === "all_apps");
    setLook(base ? lookOf(base) : "formal"); setPrompt(base?.custom_prompt ?? "");
  };

  useEffect(() => {
    if (!app) return;
    setQuery(""); setBusy(false);
    if (app !== "new") { choose(fromRow(app)); return; }
    choose(null);
    invoke<InstalledApp[]>("get_installed_app_options").then(setInstalled, () => setInstalled([]));
    invoke<PlaceOptions>("get_formatting_place_options").then(
      options => setRecent(options.apps.map(item => appKey(item.identity.value))),
      () => setRecent([]),
    );
  }, [app]); // eslint-disable-line react-hooks/exhaustive-deps

  const currentKind = useMemo(() => new Map(apps.map(row => [row.key, row.category])), [apps]);
  const listed = installed.filter(item => matches(query, item.name));
  const recentApps = query ? [] : recent.map(key => installed.find(item => appKey(item.identity.value) === key)).filter((item): item is InstalledApp => !!item).slice(0, 4);
  const otherApps = listed.filter(item => !recentApps.includes(item));
  const pick = (item: InstalledApp) => choose({
    key: appKey(item.identity.value), name: item.name, icon_url: item.icon_url, site: false, catalog: item.catalog_category,
    target: { kind: "app", identity: item.identity, label: item.name },
  });

  const confirm = useConfirm();
  const notify = useToast();
  /** Closes this dialog and asks first: the app loses its own formatting (a catalogued app goes back to its kind). */
  const askRemove = () => {
    if (!rule || !picked) return;
    const reset = Boolean(picked.catalog);
    const id = rule.id;
    onClose();
    confirm({
      title: reset ? t("confirm.reset_title", { name: picked.name }) : t("confirm.remove_title", { name: picked.name }),
      description: reset ? t("confirm.reset_description", { kind: t(`kinds.${picked.catalog}.label`) }) : t("confirm.remove_description"),
      confirm: reset ? t("app.reset") : t("app.remove"),
      onConfirm: async () => {
        try { await invoke("delete_formatting_rule", { id }); onSaved(); }
        catch (failure) { notify({ tone: "danger", title: errorMessage(failure) }); throw failure; }
      },
    });
  };
  const remove = async () => {
    if (!rule) return;
    setBusy(true);
    try { await invoke("delete_formatting_rule", { id: rule.id }); onSaved(); onClose(); }
    catch (failure) { setError(errorMessage(failure)); }
    finally { setBusy(false); }
  };

  const save = async (event?: FormEvent) => {
    event?.preventDefault();
    if (!picked) { setError(t("add_dialog.pick")); return; }
    if (kind === undefined) { setError(t("add_dialog.pick_kind")); return; }
    // A catalogued app back to its kind, with no style of its own: nothing to keep.
    if (!custom && picked.catalog && kind === picked.catalog) { if (rule) await remove(); else { onSaved(); onClose(); } return; }
    setBusy(true); setError(null);
    const draft = {
      name: picked.name, target: picked.target, category: kind, custom,
      ...fromLook(look, rule?.style ?? "formal"), custom_prompt: look === "raw" ? "" : prompt, enabled: true,
    };
    try {
      if (rule) await invoke("edit_formatting_rule", { id: rule.id, draft });
      else await invoke("add_formatting_rule", { draft });
      onSaved(); onClose();
    } catch (failure) {
      setError((failure as { code?: string })?.code === "conflict" ? t("errors.conflict") : errorMessage(failure));
    } finally { setBusy(false); }
  };

  /** Its own style starts from the look it has now, so turning it on changes nothing until a style is picked. */
  const turnCustom = (next: boolean) => {
    if (next && !rule) {
      const base: Rule | undefined = (kind ? kindRule(rules, kind) : undefined) ?? rules.find(item => item.target.kind === "all_apps");
      if (base) { setLook(lookOf(base)); setPrompt(base.custom_prompt); }
    }
    setCustom(next);
  };

  const adding = app === "new";
  const row = (item: InstalledApp) => {
    const key = appKey(item.identity.value), now = currentKind.has(key) ? currentKind.get(key) : item.catalog_category;
    return (
      <li key={key}>
        <button type="button" onClick={() => pick(item)}
          className="flex h-11 w-full items-center gap-3 rounded-[8px] px-2 text-left transition-colors duration-150 hover:bg-tint">
          <AppIcon src={item.icon_url} name={item.name} size={24} />
          <span className="min-w-0 flex-1 truncate text-[14px] text-ink">{item.name}</span>
          {now && <span className="sz-label">{t(`kinds.${now}.label`)}</span>}
        </button>
      </li>
    );
  };

  return (
    <Dialog
      open={app !== null}
      onClose={onClose}
      width={600}
      title={adding ? t("add_dialog.title") : picked?.name ?? ""}
      actions={<>
        {rule && <Button variant="danger" className="mr-auto" disabled={busy} onClick={askRemove}>{picked?.catalog ? t("app.reset") : t("app.remove")}</Button>}
        {error && <span role="alert" className={cx("text-[13px] text-danger", !rule && "mr-auto")}>{error}</span>}
        <Button variant="ghost" onClick={onClose}>{tApp("actions.cancel")}</Button>
        <Button variant="primary" loading={busy} disabled={adding && !picked} onClick={() => save()}>{adding ? t("add") : tApp("actions.save")}</Button>
      </>}
    >
      <form onSubmit={save} className="flex flex-col gap-6 pb-2">
        {adding && (
          <FieldGroup label={t("add_dialog.app")} id="app-pick">
            {picked ? (
              <div className="flex h-10 items-center gap-3 rounded-[8px] border border-line-strong px-3">
                <AppIcon src={picked.icon_url} name={picked.name} size={26} />
                <span className="min-w-0 flex-1 truncate text-[14px] font-medium text-ink">{picked.name}</span>
                <Button size="sm" onClick={() => choose(null)}>{t("kinds.edit")}</Button>
              </div>
            ) : (
              <>
                <SearchField value={query} onChange={event => setQuery(event.target.value)} placeholder={t("add_dialog.search")} aria-label={t("add_dialog.search")} />
                <div className="-mx-2 max-h-[280px] overflow-y-auto">
                  {recentApps.length > 0 && <>
                    <div className="sz-label px-2 pt-3 pb-1">{t("add_dialog.recent")}</div>
                    <ul>{recentApps.map(row)}</ul>
                    <div className="sz-label px-2 pt-3 pb-1">{t("add_dialog.all")}</div>
                  </>}
                  <ul>{otherApps.map(row)}</ul>
                  {installed.length > 0 && listed.length === 0 && <p className="px-2 py-4 text-[14px] text-muted">{t("add_dialog.none")}</p>}
                </div>
              </>
            )}
          </FieldGroup>
        )}
        {picked && (
          <>
            <FieldGroup label={t("app.what")} id="app-kind">
              <KindPicker value={kind} onChange={setKind} labelledBy="app-kind" />
            </FieldGroup>
            <div className="flex items-center justify-between gap-6">
              <div className="text-[14px] text-ink">{t("app.custom")}</div>
              <Toggle checked={custom} onChange={turnCustom} label={t("app.custom")} />
            </div>
            {custom && (
              <>
                <FieldGroup label={t("style")} id="app-style">
                  <StylePicker name="app-style" value={look} onChange={setLook} compact />
                </FieldGroup>
                {look !== "raw" && <Instructions id="app-prompt" value={prompt} onChange={setPrompt} />}
              </>
            )}
          </>
        )}
      </form>
    </Dialog>
  );
}
