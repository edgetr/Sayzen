import {
  RiAddLine, RiArrowDownSLine, RiComputerLine, RiDraggable, RiGlobalLine, RiMacLine, RiMore2Line,
} from "@remixicon/react";
import sayzenIcon from "@/assets/icon.png";
import { useMemo, useState, type DragEvent, type FormEvent, type ReactNode } from "react";
import { errorMessage, invoke, platform } from "@/lib/bridge";
import { homePath } from "@/lib/paths";
import { useAnswered, useNative } from "@/lib/useNative";
import { Button, Callout, Dialog, FormField, IconButton, Menu, SearchField, Spinner, TextField, Toggle, cx, useToast } from "@/ui";
import { ServerDialog } from "../commands/ServerDialog";
import { ToolRow, policyOf } from "../commands/ToolRow";
import { builtinServers, type Policy, type Server, type Snapshot, type Tool } from "../commands/types";
import { BuildServerDialog } from "./BuildServer";
import { SectionLoading, Status, useT } from "./parts";
import { ToolSettings, toolRulesId } from "./ToolSettings";

/** Swift: WebCoordinator+Connections.swift connectionsPayload(). */
type Kind = "mac" | "google" | "remote" | "custom";
type Category = "mail" | "files" | "work" | "design" | "developer" | "business" | "custom";
type State = "checking" | "enabled" | "disabled" | "error" | "sign_in" | "needs_access";
export type Connection = {
  id: string; name: string; kind: Kind; category: Category; site?: string; url?: string | null;
  connected: boolean; enabled?: boolean; status?: State; available?: boolean; connecting: boolean; account?: string | null;
  icon_url?: string | null; can_request_access?: boolean; check_error?: string;
  server?: Server; tools?: Tool[]; approval?: Record<string, string>;
};
type Payload = { connections: Connection[]; order: string[]; google_ready: boolean; configuration_error?: string | null };

/** The engine's failure in the person's language: its code names the words (WebCoordinator+Connections.swift
    connectionFailure); anything without words of its own keeps the engine's message. */
function useDescribe() {
  const { t } = useT();
  return (failure: unknown) => {
    const code = (failure as { code?: string } | null)?.code ?? "";
    return code.startsWith("connection_") ? t(`connections.errors.${code.slice("connection_".length)}`, { defaultValue: errorMessage(failure) }) : errorMessage(failure);
  };
}
const cancelledCode = "connection_cancelled";
const isCancelled = (failure: unknown) => (failure as { code?: string } | null)?.code === cancelledCode;

/** A connector added by address that signs in on another site than its own (OAuth.swift OAuthElsewhere): the engine
    waits for the person's word, and a yes sends back exactly the issuer and hosts it named. An engine that doesn't
    send them leaves the failure worded like any other. */
type Elsewhere = { connector: string; issuer: string; hosts: string[] };
function elsewhereOf(failure: unknown): Elsewhere | null {
  const value = failure as { code?: string; detail?: Partial<Elsewhere> } | null;
  const detail = value?.code === "connection_elsewhere" ? value.detail : undefined;
  if (!detail || typeof detail.connector !== "string" || typeof detail.issuer !== "string" || !Array.isArray(detail.hosts) || !detail.hosts.length) return null;
  return { connector: detail.connector, issuer: detail.issuer, hosts: detail.hosts.filter(host => typeof host === "string") };
}
const trustedArgs = (trusted?: Elsewhere) => trusted ? { trusted_sign_in: { issuer: trusted.issuer, hosts: trusted.hosts } } : {};
/** "Sign in on another site?", naming the connector's host and the sign-in's. */
function useElsewhereWords(elsewhere: Elsewhere | null) {
  const { t, i18n } = useT();
  if (!elsewhere) return null;
  const values = { connector: elsewhere.connector, hosts: new Intl.ListFormat(i18n.language, { type: "conjunction" }).format(elsewhere.hosts) };
  return { title: t("connections.elsewhere_title"), description: t("connections.elsewhere_body", values), trust: t("connections.elsewhere_trust", values) };
}

const categories = ["all", "mail", "files", "work", "design", "developer", "business"] as const;
type Filter = (typeof categories)[number];

/** A path that wraps after a slash, not in the middle of a name. */
const breakable = (path: string) => path.split(/(?<=[\\/])/).flatMap((part, index) => (index ? [<wbr key={index} />, part] : [part]));

// Bundled product marks (CC0): github.com/gilbarbara/logos via @iconify-json/logos 1.2.21
// and simple-icons 11.15.0 (Atlassian, Canva, Stripe, Supabase, Webflow). No requests to service sites.
const marks = import.meta.glob<string>("../../assets/connections/*.svg", { eager: true, query: "?url", import: "default" });
const mark = (id: string) => marks[`../../assets/connections/${id}.svg`];
const tile = "flex size-10 shrink-0 items-center justify-center rounded-[10px]";
function Tile({ connection }: { connection: Connection }) {
  const [failed, setFailed] = useState<string>();
  const native = connection.kind === "mac" && connection.icon_url;
  const id = connection.kind === "custom" ? "mcp" : connection.id;
  const src = native && native !== failed ? native : undefined;
  return (
    <span aria-hidden data-connection-icon={id} className={cx(tile, !src && "bg-white shadow-[inset_0_0_0_1px_rgba(0,0,0,0.07)]")}>
      {src ? <img alt="" draggable={false} className="size-12 max-w-none shrink-0" src={src} onError={() => setFailed(src)} />
        : <img alt="" draggable={false} className={cx("object-contain", connection.kind === "mac" ? "size-10 rounded-[10px]" : "size-[26px]")} src={mark(id) ?? mark("mcp")} />}
    </span>
  );
}

/** One card of the page: a solid raised surface with a hairline, with room for a menu to open past its edge (a card
    that holds an open menu sits above the cards after it, and that menu is solid). */
const card = "relative rounded-[12px] border border-line bg-raised has-[[role=menu]]:z-20 [&_[role=menu]]:!bg-[var(--sz-raised-base)]";
/** The button that opens a row's tools under it: how many there are, and a chevron that turns. */
function ToolsButton({ count, open, controls, name, onClick }: { count: number; open: boolean; controls: string; name: string; onClick: () => void }) {
  const { t } = useT();
  const words = t("connections.tools", { count });
  return (
    <Button size="sm" variant="ghost" aria-expanded={open} aria-controls={controls} aria-label={`${name}: ${words}`} onClick={onClick} className="flex-row-reverse"
      icon={<RiArrowDownSLine size={16} className={cx("transition-transform duration-200", open && "rotate-180")} />}>
      {words}
    </Button>
  );
}

/** Settings › Connections: everything Sayzen can use, in one place. What's connected, in the person's order;
    Sayzen's own built-in tools; how tools run; and everything that can still be connected. */
function ConnectionsSection() {
  const { t } = useT();
  const notify = useToast();
  const describe = useDescribe();
  /** Runs an engine call; a failure becomes a toast in the person's language, a cancelled sign-in none. */
  const run = async <T,>(work: () => Promise<T>): Promise<T | undefined> => {
    try { return await work(); }
    catch (failure) {
      if (!isCancelled(failure)) notify({ tone: "danger", title: t("connections.failed"), description: describe(failure) });
      // The engine may have recorded the failure (a refresh that found the server gone): show what's true now.
      reload(); return undefined;
    }
  };
  const { data, error, reload, setData } = useNative<Payload>("get_connections", {}, ["connections-changed", "mcp-servers-changed"]);
  // Sayzen's own tools and how tools run come from the same listing the engine keeps in mcp.json.
  const { data: snapshot, setData: setSnapshot, reload: reloadSnapshot } = useNative<Snapshot>("list_mcp_servers", {}, ["mcp-servers-changed"]);
  // Where mcp.json is, for whoever edits it by hand.
  const { data: configPath } = useNative<string>("get_mcp_config_path");
  const [query, setQuery] = useState("");
  const [filter, setFilter] = useState<Filter>("all");
  const [adding, setAdding] = useState<"address" | "program" | "build" | null>(null);
  const [editing, setEditing] = useState<Server | null>(null);
  const [leaving, setLeaving] = useState<Connection | null>(null);

  const order = useMemo(() => data?.order ?? [], [data]);
  const connected = useMemo(() => {
    const list = (data?.connections ?? []).filter(item => item.connected && (item.kind !== "mac" || item.enabled));
    const rank = (item: Connection) => { const index = order.indexOf(item.id); return index < 0 ? Number.MAX_SAFE_INTEGER : index; };
    return list.sort((a, b) => rank(a) - rank(b) || a.name.localeCompare(b.name));
  }, [data, order]);
  const unconnected = useMemo(() => (data?.connections ?? []).filter(item => item.kind !== "custom" && !(item.connected && (item.kind !== "mac" || item.enabled))), [data]);
  // Only the kinds something is left to connect in; the filter falls back to All when its last one connects.
  const shownCategories = categories.filter(value => value === "all" || unconnected.some(item => item.category === value));
  const shownFilter = shownCategories.includes(filter) ? filter : "all";
  const available = useMemo(() => {
    const needle = query.trim().toLocaleLowerCase();
    return unconnected.filter(item => shownFilter === "all" || item.category === shownFilter)
      .filter(item => !needle || item.name.toLocaleLowerCase().includes(needle) || t(`connections.about.${item.id}`).toLocaleLowerCase().includes(needle));
  }, [unconnected, shownFilter, query, t]);

  const call = async (command: string, args: Record<string, unknown>) => {
    const next = await invoke<Payload>(command, args); setData(next); return next;
  };
  const connect = async (item: Connection) => {
    try {
      const next = await call("connect", { id: item.id });
      if (next.connections.find(entry => entry.id === item.id)?.status === "enabled") notify({ tone: "success", title: t("connections.added", { name: item.name }) });
    } catch (failure) {
      // A sign-in the person cancelled needs no message.
      if (!isCancelled(failure)) notify({ tone: "danger", title: t("connections.failed"), description: describe(failure) });
      reload();
    }
  };
  const cancel = (item: Connection) => { run(() => call("cancel_connect", { id: item.id })); };
  /** Signs one of the person's own connectors in again; one that signs in on another site asks first, as when it was added. */
  const [asking, setAsking] = useState<{ item: Connection; elsewhere: Elsewhere } | null>(null);
  const askingWords = useElsewhereWords(asking?.elsewhere ?? null);
  const signInAddress = async (item: Connection, trusted?: Elsewhere) => {
    try { await call("connect_by_address", { url: item.url, name: item.name, replacing: item.id, ...trustedArgs(trusted) }); }
    catch (failure) {
      const elsewhere = elsewhereOf(failure);
      if (elsewhere) { setAsking({ item, elsewhere }); return; }
      if (!isCancelled(failure)) notify({ tone: "danger", title: t("connections.failed"), description: describe(failure) });
      reload();
    }
  };
  const signInAgain = (item: Connection) => item.kind === "custom" ? signInAddress(item) : connect(item);
  const move = (item: Connection, step: number) => {
    const ids = connected.map(entry => entry.id), from = ids.indexOf(item.id), to = from + step;
    if (from < 0 || to < 0 || to >= ids.length) return;
    ids.splice(to, 0, ids.splice(from, 1)[0]);
    run(() => call("reorder_connections", { order: ids }));
  };

  /** A change to one tool: the engine answers with the whole listing, which both lists here are drawn from. */
  const changeTool = (command: string, args: Record<string, unknown>) => run(async () => { setSnapshot(await invoke<Snapshot>(command, args)); reload(); });
  const setPolicy = (tool: Tool, policy: Policy) => changeTool("update_mcp_tool_approval_policy", { serverId: tool.server_id, toolName: tool.name, policy });
  const setToolEnabled = (tool: Tool, enabled: boolean) => changeTool("update_mcp_tool_enabled", { serverId: tool.server_id, toolName: tool.name, enabled });
  const showRules = () => { const rules = document.getElementById(toolRulesId); rules?.scrollIntoView({ behavior: "smooth", block: "start" }); rules?.focus({ preventScroll: true }); };
  /** Reads mcp.json again after it was edited by hand, and starts the servers that are on afresh. Sayzen also notices
      an edit by itself; this is for when it should happen now. */
  const reloadConfig = async () => {
    try {
      setSnapshot(await invoke<Snapshot>("reload_mcp_config")); reload();
      notify({ tone: "success", title: t("connections.config_reloaded") });
    } catch (failure) {
      notify({ tone: "danger", title: t("connections.config_error"), description: errorMessage(failure) }); reload();
    }
  };
  const openConfig = () => run(() => invoke("open_mcp_config_file"));

  if (error && !data) return <Callout tone="danger" title={t("errors.failed")} action={<Button size="sm" onClick={() => { reload(); reloadSnapshot(); }}>{t("connections.retry")}</Button>}>{error.message}</Callout>;
  if (!data) return <div className="flex justify-center py-16 text-muted"><Spinner size={20} /></div>;

  return (
    <div>
      {/* A broken mcp.json: say so rather than look as if nothing were connected. */}
      {data.configuration_error && (
        <div className="mb-6">
          <Callout tone="danger" title={t("connections.config_error")}
            action={<div className="flex gap-2">
              <Button size="sm" variant="ghost" onClick={reloadConfig}>{t("connections.reload")}</Button>
              <Button size="sm" onClick={openConfig}>{t("connections.open_config")}</Button>
            </div>}>
            <span data-selectable className="break-words">{data.configuration_error}</span>
          </Callout>
        </div>
      )}
      {/* "Run tools without asking" turns every Ask first on this page into Always allow: say so above the lists. */}
      {snapshot?.allow_all_tools && (
        <div className="mb-6">
          <Callout action={<Button size="sm" onClick={showRules}>{t("connections.rules.change")}</Button>}>{t("connections.rules.allow_all_on")}</Callout>
        </div>
      )}

      <ConnectedList items={connected} onReorder={ids => run(() => call("reorder_connections", { order: ids }))}
        onMove={move} onToggle={(item, enabled) => run(() => call("set_connection_enabled", { id: item.id, enabled }))}
        onSignIn={signInAgain} onCancel={cancel} onLeave={setLeaving} onEdit={item => item.server && setEditing(item.server)}
        onRefresh={item => run(() => call("refresh_connection", { id: item.id }))}
        onOpenFolder={item => { if (item.server) run(() => invoke("open_mcp_server_folder", { id: item.server?.id })); }}
        onPolicy={setPolicy} onToolEnabled={setToolEnabled} />

      <BuiltinTools snapshot={snapshot} onPolicy={setPolicy} onToolEnabled={setToolEnabled} />
      <ToolSettings snapshot={snapshot} onSnapshot={setSnapshot} />

      <section aria-labelledby="connections-add" className="mb-8">
        <div className="mb-3 flex items-end justify-between gap-4 px-1">
          <h2 id="connections-add" className="sz-title">{t("connections.add")}</h2>
          <Menu items={[
            { label: t("connections.add_address"), onSelect: () => setAdding("address") },
            { label: t("connections.add_program"), onSelect: () => setAdding("program") },
            { label: t("connections.add_build"), onSelect: () => setAdding("build") },
            { label: t("connections.import_config"), onSelect: () => run(async () => { await invoke("import_mcp_config_folder"); reload(); }) },
            "separator",
            // The file itself, with where it is: for editing by hand, then reading it again.
            { label: (
              <span className="flex min-w-0 flex-col">
                {t("connections.open_config")}
                {configPath && <span className="w-max max-w-[280px] text-[12px] text-muted">{breakable(homePath(configPath))}</span>}
              </span>
            ), onSelect: openConfig },
            { label: t("connections.reload_config"), onSelect: reloadConfig },
          ]} trigger={(toggle, open) => (
            <Button variant="ghost" size="sm" icon={<RiAddLine size={16} />} aria-haspopup="menu" aria-expanded={open} onClick={toggle}>{t("connections.add_own")}</Button>
          )} />
        </div>
        <SearchField className="mb-3 w-[260px] max-w-full" placeholder={t("connections.search")} aria-label={t("connections.search")} value={query} onChange={event => setQuery(event.target.value)} />
        {/* The kinds as small buttons that wrap onto a second line rather than squeeze their words. */}
        <div role="tablist" aria-label={t("connections.add")} className="mb-4 flex flex-wrap gap-2">
          {shownCategories.map(value => (
            <button key={value} type="button" role="tab" aria-selected={value === shownFilter} onClick={() => setFilter(value)}
              className={cx("h-8 rounded-[8px] border px-3 text-[13px] font-medium whitespace-nowrap transition-colors duration-150",
                value === shownFilter ? "border-transparent bg-tint-strong text-ink" : "border-line bg-raised text-ink-2 hover:bg-tint hover:text-ink")}>
              {t(`connections.categories.${value}`)}
            </button>
          ))}
        </div>
        {available.length === 0 ? (
          <p className="px-1 py-6 text-[14px] text-muted">{query.trim() ? t("connections.none_found", { query: query.trim() }) : null}</p>
        ) : (
          <ul className="grid grid-cols-[repeat(auto-fill,minmax(min(100%,320px),1fr))] gap-3">
            {available.map(item => (
              <li key={item.id} className={cx(card, "flex items-center gap-4 px-5 py-4")}>
                <Tile connection={item} />
                <div className="min-w-0 flex-1">
                  <div className="truncate text-[15px] font-medium text-ink">{item.name}</div>
                  <p className="mt-0.5 line-clamp-2 text-[13px] text-muted">{item.kind === "google" && !item.available ? t("connections.not_in_build_note") : t(`connections.about.${item.id}`)}</p>
                </div>
                {item.connecting ? (
                  <div className="flex shrink-0 flex-col items-end gap-1">
                    <span className="flex items-center gap-2 text-[12px] text-muted"><Spinner size={13} />{t("connections.connecting")}</span>
                    <Button size="sm" variant="ghost" onClick={() => cancel(item)}>{t("connections.cancel")}</Button>
                  </div>
                ) : item.kind === "google" && !item.available ? (
                  <Status tone="plain">{t("connections.not_in_build")}</Status>
                ) : (
                  <Button size="sm" variant="secondary" onClick={() => connect(item)}>{t("connections.connect")}</Button>
                )}
              </li>
            ))}
          </ul>
        )}
      </section>

      {adding === "build" && <BuildServerDialog onClose={() => setAdding(null)} onBuilt={() => { reload(); reloadSnapshot(); }} />}
      {adding === "address" && <AddressDialog onClose={() => setAdding(null)} onConnected={(next, name) => { setData(next); setAdding(null); notify({ tone: "success", title: t("connections.added", { name }) }); }} />}
      {(adding === "program" || editing) && (
        <ServerDialog server={editing} existing={(data.connections.map(item => item.server).filter(Boolean) as Server[])}
          onClose={() => { setAdding(null); setEditing(null); }}
          onSaved={(_snapshot: Snapshot, failure?: string) => {
            setAdding(null); setEditing(null); reload();
            if (failure) notify({ tone: "danger", title: t("connections.failed"), description: failure });
          }} />
      )}
      <Dialog open={!!leaving} onClose={() => setLeaving(null)} width={440}
        title={leaving ? t("connections.disconnect_title", { name: leaving.name }) : ""}
        description={leaving ? t(leaving.kind === "mac" ? "connections.disconnect_mac_body" : "connections.disconnect_body", { name: leaving.name }) : undefined}
        actions={<>
          <Button variant="ghost" onClick={() => setLeaving(null)}>{t("connections.cancel")}</Button>
          <Button variant="destructive" onClick={async () => { const item = leaving; setLeaving(null); if (item) await run(() => call("disconnect", { id: item.id })); }}>{t("connections.menu.disconnect")}</Button>
        </>} />
      <Dialog open={!!asking} onClose={() => setAsking(null)} width={460} title={askingWords?.title ?? ""} description={askingWords?.description}
        actions={<>
          <Button variant="ghost" onClick={() => setAsking(null)}>{t("connections.cancel")}</Button>
          <Button variant="primary" onClick={() => { const value = asking; setAsking(null); if (value) signInAddress(value.item, value.elsewhere); }}>{t("connections.elsewhere_continue")}</Button>
        </>}>
        <p className="text-[14px] text-ink-2">{askingWords?.trust}</p>
      </Dialog>
    </div>
  );
}

/** The connected list, in the person's order: drag a row by its handle, or move it from its menu. */
function ConnectedList({ items, onReorder, onMove, onToggle, onSignIn, onCancel, onLeave, onEdit, onRefresh, onOpenFolder, onPolicy, onToolEnabled }: {
  items: Connection[]; onReorder: (ids: string[]) => void; onMove: (item: Connection, step: number) => void;
  onToggle: (item: Connection, enabled: boolean) => void; onSignIn: (item: Connection) => void; onCancel: (item: Connection) => void; onLeave: (item: Connection) => void; onEdit: (item: Connection) => void;
  onRefresh: (item: Connection) => void; onOpenFolder: (item: Connection) => void; onPolicy: (tool: Tool, policy: Policy) => void; onToolEnabled: (tool: Tool, enabled: boolean) => void;
}) {
  const { t } = useT();
  const [dragging, setDragging] = useState<string | null>(null);
  const [preview, setPreview] = useState<string[] | null>(null);
  const ids = preview ?? items.map(item => item.id);
  const shown = ids.map(id => items.find(item => item.id === id)).filter(Boolean) as Connection[];

  const over = (event: DragEvent, target: string) => {
    if (!dragging || dragging === target) return;
    event.preventDefault();
    const next = ids.filter(id => id !== dragging);
    next.splice(next.indexOf(target) + (ids.indexOf(dragging) < ids.indexOf(target) ? 1 : 0), 0, dragging);
    setPreview(next);
  };
  const drop = () => { if (preview && preview.join() !== items.map(item => item.id).join()) onReorder(preview); setDragging(null); setPreview(null); };

  return (
    <section aria-labelledby="connections-connected" className="mb-8">
      <div className="mb-3 px-1"><h2 id="connections-connected" className="sz-title">{t("connections.connected")}</h2></div>
      {shown.length === 0 ? (
        <div className={cx(card, "px-5 py-6 text-[14px] text-muted")}>{t("connections.empty")}</div>
      ) : (
        <ul className="flex flex-col gap-3" onDragOver={event => dragging && event.preventDefault()} onDrop={drop}>
          {shown.map((item, index) => (
            <ConnectedRow key={item.id} item={item} first={index === 0} last={index === shown.length - 1} dragging={dragging === item.id}
              onDragStart={() => setDragging(item.id)} onDragOver={event => over(event, item.id)} onDragEnd={drop}
              onMove={step => onMove(item, step)} onToggle={enabled => onToggle(item, enabled)} onSignIn={() => onSignIn(item)} onCancel={() => onCancel(item)}
              onLeave={() => onLeave(item)} onEdit={() => onEdit(item)} onRefresh={() => onRefresh(item)} onOpenFolder={() => onOpenFolder(item)} onPolicy={onPolicy} onToolEnabled={onToolEnabled} />
          ))}
        </ul>
      )}
    </section>
  );
}

function ConnectedRow({ item, first, last, dragging, onDragStart, onDragOver, onDragEnd, onMove, onToggle, onSignIn, onCancel, onLeave, onEdit, onRefresh, onOpenFolder, onPolicy, onToolEnabled }: {
  item: Connection; first: boolean; last: boolean; dragging: boolean;
  onDragStart: () => void; onDragOver: (event: DragEvent) => void; onDragEnd: () => void; onMove: (step: number) => void;
  onToggle: (enabled: boolean) => void; onSignIn: () => void; onCancel: () => void; onLeave: () => void; onEdit: () => void; onRefresh: () => void; onOpenFolder: () => void;
  onPolicy: (tool: Tool, policy: Policy) => void; onToolEnabled: (tool: Tool, enabled: boolean) => void;
}) {
  const { t } = useT();
  const [open, setOpen] = useState(false);
  const [draggable, setDraggable] = useState(false);
  // Sayzen's own tools (Apple's apps, Google's) are worded here in the person's language; a service's own MCP
  // tools keep the names the service gives them.
  const worded = (tool: Tool): Tool => item.kind === "mac" || item.kind === "google"
    ? { ...tool, title: t(`connections.tool_words.${tool.name}.title`, { defaultValue: tool.title ?? tool.name }), description: t(`connections.tool_words.${tool.name}.about`, { defaultValue: tool.description ?? "" }) }
    : tool;
  const tools = (item.tools ?? []).map(worded).sort((a, b) => (a.title ?? a.name).localeCompare(b.title ?? b.name));
  const status: State = item.status ?? "enabled";
  const approval = item.approval ?? {};
  const panel = `connection-tools-${item.id}`;
  const describe = useDescribe();
  const failure = item.check_error ? describe({ code: item.check_error }) : item.server?.last_failure ? describe({ code: item.server.last_failure.code, message: item.server.last_failure.detail }) : null;

  const hasTools = tools.length > 0 && status !== "disabled";
  // A sign-in that ended is said once, by the button that fixes it.
  const offersSignIn = status === "sign_in" && !item.connecting;

  return (
    <li draggable={draggable} onDragStart={event => { event.dataTransfer.effectAllowed = "move"; event.dataTransfer.setData("text/plain", item.id); onDragStart(); }}
      onDragOver={onDragOver} onDragEnd={() => { setDraggable(false); onDragEnd(); }}
      className={cx(card, "transition-opacity duration-150", dragging && "opacity-50")}>
      {/* Who it is on the left, its controls on the right. The name keeps its room: on a narrow window the controls
          go under it rather than squeeze it, and a status goes under the name before the name is cut. */}
      <div className="flex flex-wrap items-center gap-x-4 gap-y-3 py-4 pr-5 pl-2">
        <div className="flex min-w-[250px] flex-1 items-center gap-4">
          <span aria-label={t("connections.drag", { name: item.name })} title={t("connections.drag", { name: item.name })}
            onPointerDown={() => setDraggable(true)} onPointerUp={() => setDraggable(false)}
            className="flex h-10 w-5 shrink-0 cursor-grab items-center justify-center text-faint hover:text-ink-2 active:cursor-grabbing">
            <RiDraggable size={16} />
          </span>
          <Tile connection={item} />
          <div className="min-w-0 flex-1">
            <div className="flex flex-wrap items-center gap-x-3 gap-y-1">
              <h3 className="min-w-0 truncate text-[15px] font-medium text-ink">{item.name}</h3>
              {status !== "enabled" && !offersSignIn && !item.can_request_access && <Status tone={status === "disabled" || status === "checking" ? "plain" : status === "error" ? "danger" : "warning"}>{t(`connections.status.${status}`)}</Status>}
            </div>
            <p data-selectable className="mt-0.5 truncate text-[13px] text-muted">
              {item.account ? (status === "enabled" ? t("connections.account", { account: item.account }) : item.account) : item.kind === "custom" ? item.url ?? item.server?.command : t(`connections.about.${item.id}`, { defaultValue: "" })}
            </p>
          </div>
        </div>
        {/* The same columns in every row, from the right: the switch (or its room, for Apple's apps, which have
            none), the menu, then the row's tools and what it asks for. */}
        <div className="ml-auto flex shrink-0 items-center gap-2">
          {item.connecting ? (
            <span className="flex items-center gap-2 text-[12px] text-muted"><Spinner size={13} />{t("connections.connecting")}
              <Button size="sm" variant="ghost" onClick={onCancel}>{t("connections.cancel")}</Button></span>
          ) : item.can_request_access ? <Button size="sm" variant="primary" onClick={onSignIn}>{t("connections.allow_access")}</Button>
            : offersSignIn ? <Button size="sm" variant="primary" onClick={onSignIn}>{t("connections.sign_in_again")}</Button> : null}
          {hasTools && <ToolsButton count={tools.length} open={open} controls={panel} name={item.name} onClick={() => setOpen(value => !value)} />}
          <Menu items={[
            ...(first ? [] : [{ label: t("connections.menu.move_up"), onSelect: () => onMove(-1) }]),
            ...(last ? [] : [{ label: t("connections.menu.move_down"), onSelect: () => onMove(1) }]),
            ...(item.kind !== "mac" && item.enabled !== false ? [{ label: t("connections.menu.refresh"), onSelect: onRefresh }] : []),
            ...(item.site ? [{ label: t("connections.menu.site", { name: item.name }), onSelect: () => { invoke("open_connection_site", { id: item.id }).catch(() => {}); } }] : []),
            ...(item.kind === "remote" || item.kind === "google" || (item.kind === "custom" && item.server?.oauth) ? [{ label: t("connections.sign_in_again"), onSelect: onSignIn }] : []),
            // A server of the person's own that lives in a folder (one they built or imported): its files.
            ...(item.kind === "custom" && item.server?.folder ? [{ label: t("connections.menu.folder"), onSelect: onOpenFolder }] : []),
            // A program or a server set up by hand is edited as before; one signed in to by its address is signed in again instead.
            ...(item.kind === "custom" && !item.server?.oauth && item.server?.connection !== "custom" ? [{ label: t("connections.menu.edit"), onSelect: onEdit }] : []),
            { label: t("connections.menu.disconnect"), onSelect: onLeave, danger: true },
          ]} trigger={(toggle, isOpen) => (
            <IconButton label={t("connections.menu.more", { name: item.name })} aria-haspopup="menu" aria-expanded={isOpen} onClick={toggle}><RiMore2Line size={17} /></IconButton>
          )} />
          <span className="flex w-[38px] justify-end">
            {item.kind !== "mac" && <Toggle label={t("connections.use", { name: item.name })} checked={item.enabled !== false} onChange={onToggle} />}
          </span>
        </div>
      </div>

      {status === "needs_access" && !item.can_request_access && (
        <div className="px-5 pb-4">
          <Callout tone="warning">{t("connections.needs_access_note", { name: item.name })}</Callout>
        </div>
      )}
      {status === "error" && failure && (
        <div className="px-5 pb-4">
          <Callout tone="danger" action={<Button size="sm" onClick={onRefresh}>{t("connections.retry")}</Button>}><span data-selectable className="break-words">{failure}</span></Callout>
        </div>
      )}
      {hasTools && open && (
        <div id={panel} className="divide-y divide-line border-t border-line">
          {tools.map(tool => (
            <ToolRow key={tool.name} tool={tool} policy={policyOf(approval[tool.name])}
              onPolicy={policy => onPolicy(tool, policy)} onEnabled={enabled => onToolEnabled(tool, enabled)} />
          ))}
        </div>
      )}
    </li>
  );
}

/** Sayzen's own tools, a row for each kind (the web, this computer, Sayzen itself), opened like a connection's.
    Apple's Calendar, Reminders and Mail are listed above as connections, so they aren't repeated here. */
const builtinGlyphs: Record<(typeof builtinServers)[number], ReactNode> = {
  web: <RiGlobalLine size={19} />, system: platform() === "windows" ? <RiComputerLine size={19} /> : <RiMacLine size={19} />, sayzen: <img alt="" src={sayzenIcon} className="size-10" draggable={false} />,
};
function BuiltinTools({ snapshot, onPolicy, onToolEnabled }: {
  snapshot: Snapshot | undefined; onPolicy: (tool: Tool, policy: Policy) => void; onToolEnabled: (tool: Tool, enabled: boolean) => void;
}) {
  const { t } = useT();
  const [open, setOpen] = useState<string | null>(null);
  if (!snapshot) return null;
  const groups = builtinServers.map(group => ({
    group,
    tools: snapshot.tools.filter(tool => tool.server_id === group && !tool.connection).sort((a, b) => (a.title ?? a.name).localeCompare(b.title ?? b.name)),
    approval: snapshot.servers.find(server => server.id === group)?.tool_approval ?? {},
  })).filter(entry => entry.tools.length > 0);
  if (groups.length === 0) return null;
  return (
    <section aria-labelledby="connections-builtin" className="mb-8">
      <div className="mb-3 px-1"><h2 id="connections-builtin" className="sz-title">{t("connections.builtin.title")}</h2></div>
      <ul className="flex flex-col gap-3">
        {groups.map(({ group, tools, approval }) => {
          const name = t(`connections.builtin.groups.${group}`), panel = `builtin-tools-${group}`, shown = open === group;
          return (
            <li key={group} className={card}>
              <div className="flex flex-wrap items-center gap-x-4 gap-y-3 py-4 pr-5 pl-5">
                <div className="flex min-w-[220px] flex-1 items-center gap-4">
                  <span aria-hidden className={cx(tile, group !== "sayzen" && "border border-line bg-surface text-ink-2")}>{builtinGlyphs[group]}</span>
                  <div className="min-w-0 flex-1">
                    <h3 className="truncate text-[15px] font-medium text-ink">{name}</h3>
                    <p className="mt-0.5 truncate text-[13px] text-muted">{t(`connections.builtin.about.${group}`)}</p>
                  </div>
                </div>
                <div className="ml-auto flex shrink-0 items-center">
                  <ToolsButton count={tools.length} open={shown} controls={panel} name={name} onClick={() => setOpen(shown ? null : group)} />
                </div>
              </div>
              {shown && (
                <div id={panel} role="group" aria-label={name} className="divide-y divide-line border-t border-line">
                  {tools.map(tool => (
                    <ToolRow key={tool.name} tool={tool} policy={policyOf(approval[tool.name])}
                      onPolicy={policy => onPolicy(tool, policy)} onEnabled={enabled => onToolEnabled(tool, enabled)} />
                  ))}
                </div>
              )}
            </li>
          );
        })}
      </ul>
    </section>
  );
}

/** A connector of the person's own, by its address; Sayzen signs in if it asks. When the sign-in is on another site
    than the connector's own, the dialog asks first, naming both, and Continue tries again with that yes. */
function AddressDialog({ onClose, onConnected }: { onClose: () => void; onConnected: (payload: Payload, name: string) => void }) {
  const { t } = useT();
  const describe = useDescribe();
  // This attempt's own name, so Cancel stops the sign-in itself rather than only closing the dialog.
  const [operation] = useState(() => crypto.randomUUID());
  const [name, setName] = useState("");
  const [url, setUrl] = useState("");
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState<string | null>(null);
  const [elsewhere, setElsewhere] = useState<Elsewhere | null>(null);
  const words = useElsewhereWords(elsewhere);
  const submit = async (event?: FormEvent, trusted?: Elsewhere) => {
    event?.preventDefault();
    if (busy) return;
    let parsed: URL | null = null;
    try { parsed = new URL(url.trim()); } catch { parsed = null; }
    if (!parsed || !(parsed.protocol === "https:" || ["127.0.0.1", "localhost"].includes(parsed.hostname))) { setFailure(t("connections.address_invalid")); return; }
    setBusy(true); setFailure(null);
    const label = name.trim() || parsed.hostname;
    try { onConnected(await invoke<Payload>("connect_by_address", { url: parsed.toString(), name: label, operation, ...trustedArgs(trusted) }), label); }
    catch (error) {
      // The engine asks (again, if what it found changed since); any other failure goes back to the address.
      const asked = elsewhereOf(error);
      setElsewhere(asked);
      if (!asked && !isCancelled(error)) setFailure(describe(error));
    }
    finally { setBusy(false); }
  };
  // Cancel always tells the engine: a sign-in it still waits on stops, and one already over is unaffected.
  const close = () => {
    invoke("cancel_connect", { id: `op:${operation}` }).catch(() => {});
    onClose();
  };
  if (elsewhere && words) return (
    <Dialog open onClose={close} title={words.title} description={words.description}
      actions={<>
        {/* Cancel takes the focus, so a second Return doesn't say yes unread. */}
        <Button key="elsewhere-cancel" variant="ghost" autoFocus onClick={close}>{t("connections.cancel")}</Button>
        <Button key="elsewhere-continue" variant="primary" loading={busy} onClick={() => submit(undefined, elsewhere)}>{t("connections.elsewhere_continue")}</Button>
      </>}>
      <div className="flex flex-col gap-4">
        <p className="text-[14px] text-ink-2">{words.trust}</p>
        {busy && <p className="flex items-center gap-2 text-[13px] text-muted"><Spinner size={13} />{t("connections.connecting")}</p>}
      </div>
    </Dialog>
  );
  return (
    <Dialog open onClose={close} title={t("connections.address_title")} description={t("connections.address_body")}
      actions={<>
        <Button variant="ghost" onClick={close}>{t("connections.cancel")}</Button>
        <Button variant="primary" loading={busy} onClick={() => submit()}>{t("connections.connect")}</Button>
      </>}>
      <form className="flex flex-col gap-4" onSubmit={submit}>
        <FormField label={t("connections.address_name")}>
          <TextField value={name} maxLength={80} placeholder={t("connections.address_name_placeholder")} onChange={event => setName(event.target.value)} />
        </FormField>
        <FormField label={t("connections.address_url")} error={failure}>
          <TextField value={url} inputMode="url" spellCheck={false} placeholder="https://example.com/mcp" onChange={event => setUrl(event.target.value)} />
        </FormField>
        {busy && <p className="flex items-center gap-2 text-[13px] text-muted"><Spinner size={13} />{t("connections.connecting")}</p>}
        {/* Two fields submit on Enter only when the form has a submit button; Connect sits outside it. */}
        <button type="submit" hidden />
      </form>
    </Dialog>
  );
}

/** Drawn once the answers its layout depends on are in, so it opens whole instead of filling in. */
export default function Connections() {
  return useAnswered(["get_connections", "list_mcp_servers"]) ? <ConnectionsSection /> : <SectionLoading />;
}
