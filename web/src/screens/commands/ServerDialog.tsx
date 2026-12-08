import { useState, type FormEvent } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { Button, Dialog, FormField, Tabs, TextArea, TextField, useSwitchAnimation } from "@/ui";
import type { Server, Snapshot } from "./types";

type Kind = "command" | "url";
const kinds: readonly Kind[] = ["command", "url"];

const lines = (text: string) => text.split("\n").map(line => line.trim()).filter(Boolean);
/** "KEY=value" (environment) or "Name: value" (headers), one per line. */
function pairs(text: string, separator: "=" | ":") {
  const result: Record<string, string> = {};
  for (const line of lines(text)) {
    const index = line.indexOf(separator);
    if (index <= 0) return null;
    result[line.slice(0, index).trim()] = line.slice(index + 1).trim();
  }
  return result;
}
const unpair = (value: Record<string, string> | undefined, separator: string) => Object.entries(value ?? {}).map(([key, item]) => `${key}${separator}${item}`).join("\n");
const slug = (value: string) => (value.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "") || "server").slice(0, 40);

/** Adds a server (a command Sayzen starts, or a URL it calls) or edits one. The engine connects to it on save. */
export function ServerDialog({ server, existing, onClose, onSaved }: {
  server: Server | null; existing: Server[]; onClose: () => void; onSaved: (snapshot: Snapshot, failure?: string) => void;
}) {
  const { t } = useTranslation("commands");
  const [kind, setKind] = useState<Kind>(server?.server_type === "streamable_http" ? "url" : "command");
  const [name, setName] = useState(server?.name ?? "");
  const [command, setCommand] = useState(server?.command ?? "");
  const [args, setArgs] = useState((server?.args ?? []).join("\n"));
  const [env, setEnv] = useState(unpair(server?.env, "="));
  const [url, setUrl] = useState(server?.url ?? "");
  const [headers, setHeaders] = useState(unpair(server?.headers, ": "));
  const [saving, setSaving] = useState(false);
  const [failure, setFailure] = useState<{ field: string; message: string } | null>(null);

  const submit = async (event?: FormEvent) => {
    event?.preventDefault();
    const fail = (field: string, message: string) => setFailure({ field, message });
    if (!name.trim()) return fail("name", t("servers.form.name_required"));
    let id = server?.id;
    if (!id) {
      // A new server gets its own identifier; saving under an existing one would replace that server.
      const base = slug(name); id = base;
      for (let number = 2; existing.some(item => item.id === id) || ["sayzen", "system", "web"].includes(id); number++) id = `${base}-${number}`;
    }
    const value: Record<string, unknown> = {
      id, name: name.trim(), enabled: server?.enabled ?? true,
      tool_approval: server?.tool_approval ?? {}, tool_enabled: server?.tool_enabled ?? {},
      ...(server?.working_directory ? { working_directory: server.working_directory } : {}),
    };
    if (kind === "command") {
      if (!command.trim()) return fail("command", t("servers.form.command_required"));
      const environment = pairs(env, "=");
      if (!environment) return fail("env", t("servers.form.env_invalid"));
      Object.assign(value, { command: command.trim(), args: lines(args), env: environment });
    } else {
      let parsed: URL | null = null;
      try { parsed = new URL(url.trim()); } catch { /* reported below */ }
      if (!parsed || !["http:", "https:"].includes(parsed.protocol)) return fail("url", t("servers.form.url_invalid"));
      const headerValues = pairs(headers, ":");
      if (!headerValues) return fail("headers", t("servers.form.headers_invalid"));
      Object.assign(value, { url: parsed.toString(), headers: headerValues });
    }
    setSaving(true); setFailure(null);
    try { onSaved(await invoke<Snapshot>("save_mcp_server", { server: value })); }
    catch (error) {
      // The engine keeps the server even when connecting to it fails; then the list shows why.
      const snapshot = await invoke<Snapshot>("list_mcp_servers").catch(() => null);
      if (snapshot?.servers.some(item => item.id === id)) onSaved(snapshot, errorMessage(error));
      else fail("form", errorMessage(error));
    } finally { setSaving(false); }
  };

  const error = (field: string) => (failure?.field === field ? failure.message : undefined);
  const animation = useSwitchAnimation(kind, kinds);
  return (
    <Dialog open onClose={onClose} width={560} title={server ? t("servers.form.edit_title") : t("servers.form.add_title")}
      actions={<>
        {failure?.field === "form" && <span role="alert" className="mr-auto text-[13px] text-danger">{failure.message}</span>}
        <Button variant="ghost" onClick={onClose}>{t("cancel")}</Button>
        <Button variant="primary" loading={saving} onClick={() => submit()}>{server ? t("save") : t("servers.form.add")}</Button>
      </>}>
      <form className="flex flex-col gap-4" onSubmit={submit}>
        <FormField label={t("servers.form.name")} error={error("name")}>
          <TextField value={name} maxLength={80} placeholder="Linear" onChange={event => setName(event.target.value)} />
        </FormField>
        <div className="flex flex-col gap-1.5">
          <span className="sz-label">{t("servers.form.connection")}</span>
          <Tabs<Kind> value={kind} onChange={setKind} className="self-start" options={[{ value: "command", label: t("servers.form.kind.command") }, { value: "url", label: t("servers.form.kind.url") }]} />
        </div>
        <div key={kind} className="flex flex-col gap-4" style={{ animation }}>
        {kind === "command" ? (
          <>
            <FormField label={t("servers.form.command")} error={error("command")}>
              <TextField value={command} className="font-mono !text-[13px]" placeholder="npx" onChange={event => setCommand(event.target.value)} />
            </FormField>
            <FormField label={t("servers.form.args")}>
              <TextArea value={args} rows={3} className="font-mono !text-[13px]" placeholder={"-y\n@modelcontextprotocol/server-filesystem\n~/Documents"} onChange={event => setArgs(event.target.value)} />
            </FormField>
            <FormField label={t("servers.form.env")} error={error("env")}>
              <TextArea value={env} rows={2} className="!min-h-0 font-mono !text-[13px]" placeholder="API_KEY=…" onChange={event => setEnv(event.target.value)} />
            </FormField>
          </>
        ) : (
          <>
            <FormField label={t("servers.form.url")} error={error("url")}>
              <TextField value={url} type="url" className="font-mono !text-[13px]" placeholder="https://mcp.example.com/mcp" onChange={event => setUrl(event.target.value)} />
            </FormField>
            <FormField label={t("servers.form.headers")} error={error("headers")}>
              <TextArea value={headers} rows={2} className="!min-h-0 font-mono !text-[13px]" placeholder="Authorization: Bearer …" onChange={event => setHeaders(event.target.value)} />
            </FormField>
          </>
        )}
        </div>
        <button type="submit" hidden />
      </form>
    </Dialog>
  );
}
