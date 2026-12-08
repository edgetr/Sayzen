import { RiAddLine } from "@remixicon/react";
import { useCallback, useEffect, useMemo, useState } from "react";
import { useNavigation } from "@/app/navigation";
import { useTranslation } from "react-i18next";
import { invoke } from "@/lib/bridge";
import { useNative } from "@/lib/useNative";
import { Button, EmptyState, LoadError, PageHeader, SearchField, useConfirm, usePresentList, useToast } from "@/ui";
import { ColumnHeader, ListRow, NoMatch, PresentRow, RowActions, matches, useFailure } from "@/screens/library-shared";
import { SnippetDialog } from "./SnippetDialog";
import { SnippetText } from "./tags";

const COLUMNS = "minmax(0,0.8fr) minmax(0,1.4fr)";

export type Snippet = { id: string; trigger: string; content: string };

export default function Snippets() {
  const { t } = useTranslation("snippets");
  const notify = useToast();
  const fail = useFailure();
  const { data: snippets, error, reload } = useNative<Snippet[]>("get_snippets");
  const [query, setQuery] = useState("");
  const [editing, setEditing] = useState<Snippet | "new" | null>(null);
  const closeEditor = useCallback(() => setEditing(null), []);
  // snippets/new (the palette's Add a snippet) opens the add dialog once, then the plain screen stays.
  const { section, go } = useNavigation();
  useEffect(() => { if (section === "new") { setEditing("new"); go("snippets"); } }, [section, go]);

  useEffect(() => {
    window.addEventListener("focus", reload);
    return () => window.removeEventListener("focus", reload);
  }, [reload]);

  const list = snippets ?? [];
  const shown = useMemo(() => list.filter(item => matches(query, item.trigger, item.content)), [list, query]);
  const rows = usePresentList(snippets ? shown : undefined, item => item.id, { quiet: query });
  const confirm = useConfirm();
  const remove = (item: Snippet) => confirm({
    title: t("confirm_remove.title"),
    description: t("confirm_remove.description", { trigger: item.trigger }),
    confirm: t("confirm_remove.confirm"),
    onConfirm: () => invoke("delete_snippet", { id: item.id }).then(() => {
      reload(); notify({ tone: "success", title: t("deleted", { trigger: item.trigger }) });
    }, fail),
  });

  return (
    <div>
      <PageHeader
        label={snippets ? t("count", { count: list.length }) : undefined}
        title={t("title")}
        actions={<Button variant="primary" icon={<RiAddLine size={18} />} onClick={() => setEditing("new")}>{t("add")}</Button>}
      />
      {error && !snippets && <LoadError error={error} onRetry={reload} />}
      {snippets && list.length === 0 ? (
        // The header's Add snippet button is the one way in; it isn't repeated here.
        <EmptyState title={t("empty.title")} description={t("empty.description")} />
      ) : snippets && (
        <section aria-labelledby="snippets-heading">
          <SearchField value={query} onChange={event => setQuery(event.target.value)} placeholder={t("search")} aria-label={t("search")} className="mb-6 max-w-[360px]" />
          <ColumnHeader columns={COLUMNS} labels={[<span id="snippets-heading">{t("say")}</span>, t("inserts")]} />
          {shown.length === 0 && <NoMatch clear={t("clear_search")} onClear={() => setQuery("")}>{t("no_match", { query })}</NoMatch>}
          <ul>
            {rows.map(row => { const item = row.item; return (
              <PresentRow key={row.key} row={row}>
                <ListRow onOpen={() => setEditing(item)} label={`${t("edit")}: ${item.trigger}`} actions={<RowActions name={item.trigger} onDelete={() => remove(item)} />}>
                  <div className="grid items-baseline gap-6" style={{ gridTemplateColumns: COLUMNS }}>
                    <span className="truncate text-[15px] font-medium text-ink">“{item.trigger}”</span>
                    <span className="line-clamp-2 text-[14px] leading-relaxed whitespace-pre-line text-muted"><SnippetText text={item.content} /></span>
                  </div>
                </ListRow>
              </PresentRow>
            ); })}
          </ul>
        </section>
      )}
      <SnippetDialog snippet={editing} onClose={closeEditor} onSaved={reload} />
    </div>
  );
}
