import { RiAddLine, RiArrowRightLine, RiDeleteBinLine, RiDownload2Line, RiMore2Fill } from "@remixicon/react";
import { useCallback, useEffect, useMemo, useState } from "react";
import { useNavigation } from "@/app/navigation";
import { useTranslation } from "react-i18next";
import { invoke } from "@/lib/bridge";
import { useSettings } from "@/lib/settings";
import { useNative } from "@/lib/useNative";
import { Button, Collapse, EmptyState, IconButton, LoadError, Menu, PageHeader, PresentItem, SearchField, Toggle, cx, ease, fold, landWord, liftWord, play, useConfirm, usePresentList, useToast } from "@/ui";
import { ColumnHeader, ConfirmDialog, ListHeader, ListRow, NoMatch, PresentRow, RowActions, matches, useFailure } from "@/screens/library-shared";
import { TermDialog } from "./TermDialog";
import { WisprImport } from "./WisprImport";

/** A Dictionary word. `source: "projects"` marks a project name the engine found, rather than one written by hand. */
export type Term = { id: string; word: string; misspellings: string[]; source?: "projects" };
type Suggestion = { candidateId: string; heardWord: string; correctWord: string; created_at: string };
type AcceptResult = { action: "created" | "updated" | "already_exists" | "conflict"; conflictWord?: string };

/** The engine keeps up to this many hand-written terms (AppBackend.mutateTerm); project names come on top. */
const LIMIT = 100;
const COLUMNS = "minmax(0,1fr) minmax(0,1.2fr)";

/** A suggestion learned while the screen is open folds in; one that goes (accepted, dismissed, expired) fades what
 *  is left of it and folds shut. */
const openSuggestion = (row: HTMLElement) => fold(row, "open", { duration: 260 });
const closeSuggestion = (row: HTMLElement) => {
  row.querySelectorAll("[data-suggestion-part], [data-suggestion-word]").forEach(part => play(part, [{ opacity: 0 }], { duration: 120, easing: ease.linear, fill: "forwards" }));
  fold(row, "shut", { duration: 320, delay: 60 });
};

export default function Dictionary() {
  const { t } = useTranslation("dictionary");
  const notify = useToast();
  const fail = useFailure();
  const { data: terms, error, reload } = useNative<Term[]>("get_dictionary", {}, ["dictionary-updated"]);
  const { settings, update } = useSettings();
  const { data: suggestions, error: suggestionsError, reload: reloadSuggestions } = useNative<Suggestion[]>("get_correction_suggestions", {}, ["correction-learning:suggestion"]);
  // The words are drawn once the suggestions above them have answered too, so the list isn't pushed down when they land.
  const ready = terms !== undefined && (suggestions !== undefined || !!suggestionsError);
  const { data: wispr } = useNative<{ available: boolean }>("check_wisprflow_available");
  const [query, setQuery] = useState("");
  const [editing, setEditing] = useState<Term | "new" | null>(null);
  // dictionary/new (the palette's Add a word) opens the add dialog once, then the plain screen stays.
  const { section, go } = useNavigation();
  useEffect(() => { if (section === "new") { setEditing("new"); go("dictionary"); } }, [section, go]);
  const [confirmAll, setConfirmAll] = useState(false);
  const [importing, setImporting] = useState(false);
  // The dialogs refocus their first field when onClose changes, so these stay stable.
  const closeEditor = useCallback(() => setEditing(null), []);
  const closeConfirm = useCallback(() => setConfirmAll(false), []);
  const closeImport = useCallback(() => setImporting(false), []);

  // Suggestions expire after a few minutes, and a word can be learned while the window is away.
  useEffect(() => {
    const refresh = () => { reload(); reloadSuggestions(); };
    window.addEventListener("focus", refresh);
    return () => window.removeEventListener("focus", refresh);
  }, [reload, reloadSuggestions]);

  const list = terms ?? [];
  const own = useMemo(() => list.filter(term => term.source !== "projects"), [list]);
  const projects = useMemo(() => list.filter(term => term.source === "projects"), [list]);
  const shown = useMemo(() => own.filter(term => matches(query, term.word, ...term.misspellings)), [own, query]);
  const shownProjects = useMemo(() => projects.filter(term => matches(query, term.word)), [projects, query]);
  // Rows come and go with motion, except while a search swaps the list.
  const ownRows = usePresentList(terms ? shown : undefined, term => term.id, { quiet: query });
  const projectRows = usePresentList(terms ? shownProjects : undefined, term => term.id, { quiet: query });
  const suggestionRows = usePresentList(suggestions, item => item.candidateId, { exit: 380 });
  const projectsOn = settings?.dictionary_from_projects ?? true;
  const [scanning, setScanning] = useState(false);

  const confirm = useConfirm();
  const remove = (term: Term) => confirm({
    title: term.source === "projects" ? t("confirm_remove.project_title") : t("confirm_remove.title"),
    description: term.source === "projects" ? t("confirm_remove.project_description", { word: term.word }) : t("confirm_remove.description", { word: term.word }),
    confirm: term.source === "projects" ? t("confirm_remove.project_confirm") : t("confirm_remove.confirm"),
    onConfirm: () => invoke("delete_dictionary_term", { id: term.id }).then(() => {
      reload();
      notify({ tone: "success", title: term.source === "projects" ? t("projects.removed", { word: term.word }) : t("deleted", { word: term.word }) });
    }, fail),
  });
  const scan = () => {
    setScanning(true);
    invoke<{ added: number; total: number }>("scan_project_terms").then(result => {
      reload();
      notify({ ...(result.added > 0 ? { tone: "success" as const } : {}), title: t("projects.found", { count: result.added }) });
    }, fail).finally(() => setScanning(false));
  };
  const setProjectsOn = (enabled: boolean) => update({ type: "set_boolean_preference", key: "dictionary_from_projects", enabled }).then(reload, fail);
  const removeAll = () => invoke("delete_all_dictionary_terms").then(() => { reload(); notify({ tone: "success", title: t("deleted_all") }); }, error => { fail(error); throw error; });

  const accept = (item: Suggestion, row: HTMLElement | null) => invoke<AcceptResult>("accept_correction_suggestion", { candidateId: item.candidateId }).then(result => {
    if (result.action === "created" || result.action === "updated") {
      // The word travels from the suggestion to its row in the list as the rest of the suggestion fades.
      liftWord(row?.querySelector<HTMLElement>("[data-suggestion-word]") ?? null, item.correctWord);
      row?.querySelectorAll("[data-suggestion-part]").forEach(part => play(part, [{ opacity: 0 }], { duration: 120, easing: ease.linear, fill: "forwards" }));
      // A word that was already in the list has its row on screen; a new one lands when its row arrives.
      if (result.action === "updated") landWord(item.correctWord, [...document.querySelectorAll<HTMLElement>("[data-row-word]")].find(word => word.textContent?.toLocaleLowerCase() === item.correctWord.toLocaleLowerCase()) ?? null);
    }
    reload(); reloadSuggestions();
    if (result.action === "conflict") notify({ title: t("suggestions.conflict", { word: result.conflictWord ?? item.correctWord }) });
    else if (result.action === "already_exists") notify({ title: t("suggestions.exists", { word: item.correctWord }) });
    else notify({ tone: "success", title: t("suggestions.added", { word: item.correctWord }) });
  }, error => { reloadSuggestions(); fail(error); });
  const dismiss = (item: Suggestion) => invoke("dismiss_correction_suggestion", { candidateId: item.candidateId }).then(reloadSuggestions, fail);

  const menu = [
    ...(wispr?.available ? [{ label: t("import.menu"), icon: <RiDownload2Line size={17} />, onSelect: () => setImporting(true) }] : []),
    { label: t("delete_all"), icon: <RiDeleteBinLine size={17} />, danger: true, disabled: list.length === 0, onSelect: () => setConfirmAll(true) },
  ];

  return (
    <div>
      <PageHeader
        label={terms ? t("count", { count: own.length, limit: LIMIT }) : undefined}
        title={t("title")}
        actions={<>
          <Menu items={menu} trigger={(open, isOpen) => <IconButton label={t("more")} aria-haspopup="menu" aria-expanded={isOpen} onClick={open} className="size-10"><RiMore2Fill size={18} /></IconButton>} />
          <Button variant="primary" icon={<RiAddLine size={18} />} onClick={() => setEditing("new")} disabled={own.length >= LIMIT}>{t("add")}</Button>
        </>}
      />

      {/* The section folds shut with its last suggestion. */}
      <Collapse open={!!suggestions?.length} ready={suggestions !== undefined} duration={320}>
        <section className="mb-10" aria-labelledby="suggestions-heading">
          <ListHeader label={<span id="suggestions-heading">{t("suggestions.title")}</span>} />
          {suggestionRows.map(row => { const item = row.item; return (
            // The first suggestion arrives with its section, which folds open itself.
            <PresentItem as="div" key={row.key} row={row} enter={suggestionRows.length > 1 ? openSuggestion : undefined} exit={closeSuggestion} data-suggestion>
              <div className="flex items-center gap-4 border-b border-line py-3">
                <div className="flex min-w-0 flex-1 items-center gap-3 text-[15px]">
                  <span data-suggestion-part className="truncate text-faint line-through decoration-1">{item.heardWord}</span>
                  <RiArrowRightLine data-suggestion-part size={16} className="shrink-0 text-faint" aria-label={t("suggestions.becomes")} />
                  <span data-suggestion-word className="truncate font-medium text-ink">{item.correctWord}</span>
                </div>
                <span data-suggestion-part className="flex items-center gap-4">
                  <Button size="sm" variant="ghost" onClick={() => dismiss(item)}>{t("suggestions.dismiss")}</Button>
                  <Button size="sm" onClick={event => accept(item, event.currentTarget.closest<HTMLElement>("[data-suggestion]"))}>{t("suggestions.accept")}</Button>
                </span>
              </div>
            </PresentItem>
          ); })}
        </section>
      </Collapse>

      {error && !terms && <LoadError error={error} onRetry={reload} />}
      {ready && own.length === 0 ? (
        // The header's Add word button and its menu already offer what to do next; nothing is said twice.
        <EmptyState title={t("empty.title")} description={t("empty.description")} />
      ) : ready && (
        <section aria-labelledby="words-heading">
          <SearchField value={query} onChange={event => setQuery(event.target.value)} placeholder={t("search")} aria-label={t("search")} className="mb-6 max-w-[360px]" />
          <ColumnHeader columns={COLUMNS} labels={[<span id="words-heading">{t("words")}</span>, t("sounds_like")]} />
          {shown.length === 0 && shownProjects.length === 0 && (
            <NoMatch clear={t("clear_search")} onClear={() => setQuery("")}>{t("no_match", { query })}</NoMatch>
          )}
          <ul>
            {ownRows.map(row => { const term = row.item; return (
              <PresentRow key={row.key} row={row}>
                <ListRow
                  onOpen={() => setEditing(term)}
                  label={`${t("edit")}: ${term.word}`}
                  actions={<RowActions name={term.word} onDelete={() => remove(term)} />}
                >
                  <div className="grid items-baseline gap-6" style={{ gridTemplateColumns: COLUMNS }}>
                    <span data-row-word className="truncate text-[15px] font-medium text-ink">{term.word}</span>
                    <span className="truncate text-[14px] text-muted">{term.misspellings.join(", ") || <span className="text-faint">{t("no_aliases")}</span>}</span>
                  </div>
                </ListRow>
              </PresentRow>
            ); })}
          </ul>
        </section>
      )}

      {ready && (
        <section aria-labelledby="projects-heading" className="mt-12">
          <ListHeader label={<span id="projects-heading">{t("projects.title")}</span>}>
            {/* Both labels share one cell, so the button is as wide as the longer one and keeps its size when a scan starts. */}
            {projectsOn && (
              <Button size="sm" disabled={scanning} aria-busy={scanning || undefined} onClick={scan}>
                <span className="inline-grid">
                  <span className={cx("[grid-area:1/1]", scanning && "invisible")}>{t("projects.scan")}</span>
                  <span className={cx("[grid-area:1/1]", !scanning && "invisible")}>{t("projects.scanning")}</span>
                </span>
              </Button>
            )}
            <Toggle label={t("projects.toggle")} checked={projectsOn} onChange={setProjectsOn} />
          </ListHeader>
          {projectsOn && projects.length === 0 && !scanning && <p className="pt-4 text-[14px] text-faint">{t("projects.none")}</p>}
          {projectsOn && (
            <ul>
              {projectRows.map(row => { const term = row.item; return (
                <PresentRow key={row.key} row={row}>
                  <ListRow onOpen={() => setEditing(term)} label={`${t("edit")}: ${term.word}`} actions={<RowActions name={term.word} onDelete={() => remove(term)} />}>
                    <span className="truncate text-[15px] font-medium text-ink">{term.word}</span>
                  </ListRow>
                </PresentRow>
              ); })}
            </ul>
          )}
        </section>
      )}

      <TermDialog term={editing} onClose={closeEditor} onSaved={reload} />
      <ConfirmDialog open={confirmAll} onClose={closeConfirm} onConfirm={removeAll}
        title={t("confirm_all.title")} description={t("confirm_all.description", { count: list.length })} confirm={t("confirm_all.confirm")} />
      <WisprImport open={importing} onClose={closeImport} onImported={reload} terms={list} />
    </div>
  );
}
