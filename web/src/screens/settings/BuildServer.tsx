import { RiFileCopyLine } from "@remixicon/react";
import { useEffect, useState, type FormEvent } from "react";
import { errorMessage, invoke } from "@/lib/bridge";
import { homePath } from "@/lib/paths";
import { Button, Dialog, FormField, IconButton, Select, Spinner, TextField, useToast } from "@/ui";
import { Choice, Path, useT } from "./parts";

type Runtime = "uv" | "bun";
const runtimes: Runtime[] = ["uv", "bun"];
/** Swift: MCPRuntime.probe(_:). */
type Probe = { runtime?: string; installations: { path: string; version: string; source: string }[]; install_command: string };
/** Swift: MCPRuntime.scaffold(_:). */
type Built = { id: string; name: string; folder: string; runtime: Runtime; handoff_prompt: string };

/** Builds an empty MCP server of the person's own: a name, Python with uv or TypeScript with Bun (found on this
    computer, never installed by Sayzen), and the folder it goes in. Sayzen writes the server and adds it to
    Connections; the hand-off prompt then asks a coding agent to write its tools. */
export function BuildServerDialog({ onClose, onBuilt }: { onClose: () => void; onBuilt: () => void }) {
  const { t } = useT();
  const notify = useToast();
  const [name, setName] = useState("");
  const [runtime, setRuntime] = useState<Runtime>("uv");
  const [probes, setProbes] = useState<Partial<Record<Runtime, Probe | null>>>({});
  const [chosen, setChosen] = useState<Partial<Record<Runtime, string>>>({});
  const [root, setRoot] = useState<{ path: string; picked: boolean } | null>(null);
  const [building, setBuilding] = useState(false);
  const [failure, setFailure] = useState<{ field: "name" | "form"; message: string } | null>(null);
  const [built, setBuilt] = useState<Built | null>(null);

  /** Looks for the runtime on this computer's PATH; a probe that fails counts as not found. */
  const probe = (value: Runtime) => {
    setProbes(current => ({ ...current, [value]: undefined }));
    invoke<Probe>("probe_server_runtime", { runtime: value })
      .then(result => setProbes(current => ({ ...current, [value]: result })), () => setProbes(current => ({ ...current, [value]: null })));
  };
  useEffect(() => { if (!(runtime in probes)) probe(runtime); }, [runtime]); // eslint-disable-line react-hooks/exhaustive-deps
  useEffect(() => { invoke<string>("mcp_servers_root").then(path => setRoot(current => current ?? { path, picked: false }), () => {}); }, []);

  const found = probes[runtime];
  const installations = found?.installations ?? [];
  const executable = chosen[runtime] ?? installations[0]?.path;
  const runtimeName = t(`connections.build.runtimes.${runtime}`);

  const pickRoot = async () => {
    try { const path = await invoke<string | null>("pick_mcp_servers_root"); if (path) setRoot({ path, picked: true }); }
    catch (error) { setFailure({ field: "form", message: errorMessage(error) }); }
  };
  const build = async (event?: FormEvent) => {
    event?.preventDefault();
    if (building || !executable) return;
    if (!name.trim()) { setFailure({ field: "name", message: t("connections.build.name_required") }); return; }
    setBuilding(true); setFailure(null);
    try {
      setBuilt(await invoke<Built>("scaffold_mcp_server", { name: name.trim(), runtime, executable, ...(root?.picked ? { root: root.path } : {}) }));
      onBuilt();
    } catch (error) { setFailure({ field: "form", message: errorMessage(error) }); }
    finally { setBuilding(false); }
  };
  const copy = (text: string, title: string) =>
    invoke("clipboard_write_text", { text }).then(() => notify({ tone: "success", title }), () => {});

  if (built) {
    return (
      <Dialog open onClose={onClose} width={560} title={t("connections.build.done_title", { name: built.name })} description={t("connections.build.done_body")}
        actions={<>
          <Button variant="ghost" onClick={() => { invoke("open_mcp_server_folder", { id: built.id }).catch(() => {}); }}>{t("connections.menu.folder")}</Button>
          <Button variant="primary" onClick={onClose}>{t("connections.build.done")}</Button>
        </>}>
        <div className="flex items-start gap-2 rounded-[10px] border border-line bg-surface px-4 py-3.5">
          <p data-selectable className="min-w-0 flex-1 text-[13px] text-ink-2 [overflow-wrap:anywhere]">{built.handoff_prompt}</p>
          <IconButton label={t("connections.build.copy_prompt")} className="-mt-1 -mr-2" onClick={() => copy(built.handoff_prompt, t("connections.build.copied"))}>
            <RiFileCopyLine size={16} />
          </IconButton>
        </div>
      </Dialog>
    );
  }

  return (
    <Dialog open onClose={onClose} width={560} title={t("connections.build.title")} description={t("connections.build.body")}
      actions={<>
        {failure?.field === "form" && <span role="alert" className="mr-auto text-[13px] text-danger">{failure.message}</span>}
        <Button variant="ghost" onClick={onClose}>{t("connections.cancel")}</Button>
        <Button variant="primary" loading={building} disabled={!executable} onClick={() => build()}>{t("connections.build.build")}</Button>
      </>}>
      <form className="flex flex-col gap-5" onSubmit={build}>
        <FormField label={t("connections.build.name")} error={failure?.field === "name" ? failure.message : undefined}>
          <TextField value={name} maxLength={80} placeholder={t("connections.build.name_placeholder")} onChange={event => setName(event.target.value)} />
        </FormField>
        <div className="flex flex-col gap-2">
          <span className="sz-label">{t("connections.build.language")}</span>
          <div><Choice<Runtime> label={t("connections.build.language")} value={runtime} onChange={setRuntime}
            options={runtimes.map(value => ({ value, label: t(`connections.build.languages.${value}`) }))} /></div>
          {/* What it runs with: found on this computer, or how to install it. Sayzen never installs it itself. */}
          {found === undefined ? (
            <p className="flex items-center gap-2 text-[13px] text-muted"><Spinner size={13} />{t("connections.build.looking", { runtime: runtimeName })}</p>
          ) : installations.length > 1 ? (
            <Select aria-label={t("connections.build.runs_with", { runtime: runtimeName })} value={executable} onChange={event => setChosen(current => ({ ...current, [runtime]: event.target.value }))}
              options={installations.map(item => ({ value: item.path, label: homePath(item.path) }))} />
          ) : installations.length === 1 ? (
            <p className="text-[13px] text-muted">{t("connections.build.found", { runtime: runtimeName })} <code data-selectable className="font-mono text-[12px] text-ink-2">{homePath(installations[0].path)}</code></p>
          ) : (
            <div className="flex flex-col gap-2 rounded-[10px] border border-line bg-surface px-4 py-3.5">
              <p className="text-[14px] text-ink-2">{t("connections.build.missing", { runtime: runtimeName })}</p>
              <div className="flex items-center gap-2">
                {found?.install_command && <>
                  <div className="min-w-0 flex-1"><Path>{found.install_command}</Path></div>
                  <IconButton label={t("connections.build.copy_command")} onClick={() => copy(found.install_command, t("connections.build.copied"))}><RiFileCopyLine size={16} /></IconButton>
                </>}
                <Button size="sm" variant="ghost" onClick={() => probe(runtime)}>{t("connections.build.check_again")}</Button>
              </div>
            </div>
          )}
        </div>
        <div className="flex flex-col gap-1.5">
          <span className="sz-label">{t("connections.build.folder")}</span>
          <div className="flex items-center gap-3">
            <div className="min-w-0 flex-1">{root ? <Path>{homePath(root.path)}</Path> : <Spinner size={13} />}</div>
            <Button size="sm" variant="ghost" onClick={pickRoot}>{t("connections.build.change")}</Button>
          </div>
          <span className="text-[13px] text-muted">{t("connections.build.folder_note")}</span>
        </div>
        <button type="submit" hidden />
      </form>
    </Dialog>
  );
}
