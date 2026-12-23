import { RiFileCopyLine } from "@remixicon/react";
import { useState } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { Button, Card, IconButton, cx, useToast } from "@/ui";
import type { Agent, Usage } from "./types";

type State = "connected" | "ready" | "signedOut" | "missing";
const stateOf = (agent: Agent): State => (agent.status === "missing" ? "missing" : agent.status === "signedOut" ? "signedOut" : agent.connected ? "connected" : "ready");

/** Whether an agent waits for the person: to install it, sign in to it or connect it. A connected one doesn't, and
 *  takes a row (AgentRow) instead of a card. */
export const needsPerson = (agent: Agent) => stateOf(agent) !== "connected";

/** The commands an agent's card or line can run, with the one that is running now. */
function useAgentCommands(agent: Agent, onChanged: (result: unknown) => void) {
  const { t } = useTranslation("agents");
  const notify = useToast();
  const [busy, setBusy] = useState<string | null>(null);
  const run = async (command: string, done?: string, hint = t("cards.terminal_hint")) => {
    setBusy(command);
    try {
      // The answer is the agent as it is now (or all of them): shown as it is, with no second look.
      onChanged(await invoke(command, { agent: agent.id }));
      if (done) notify({ title: done, description: hint });
    } catch (failure) { notify({ tone: "danger", title: t("cards.failed"), description: errorMessage(failure) }); }
    finally { setBusy(null); }
  };
  return { busy, run, notify, t };
}

/** Whose account the agent uses and on which plan, as labels side by side. An address too long for its place breaks
 *  onto the next line rather than being cut. */
function Account({ agent, className }: { agent: Agent; className?: string }) {
  const { t } = useTranslation("agents");
  if (!agent.account && !agent.plan) return null;
  return (
    <div className={cx("sz-label flex flex-wrap gap-x-4 gap-y-0.5", className)}>
      {agent.account && <span className="min-w-0 [overflow-wrap:anywhere]" data-selectable>{agent.account}</span>}
      {agent.plan && <span className="whitespace-nowrap">{t("cards.plan_named", { plan: agent.plan.charAt(0).toUpperCase() + agent.plan.slice(1) })}</span>}
    </div>
  );
}

/** An agent that waits for the person: what it is waiting for, and the one step that gets it working. In a row of
 *  cards it stacks; alone (`only`), across the page, the step is the filled button at its right on the same line. */
export function AgentCard({ agent, onChanged, only }: { agent: Agent; onChanged: (result: unknown) => void; only: boolean }) {
  const { busy, run, notify, t } = useAgentCommands(agent, onChanged);
  const state = stateOf(agent);
  const step = only ? "primary" : "secondary";
  // Without npm or Homebrew, Install opens the agent's download page instead of Terminal.
  const page = !agent.installCommand && agent.installUrl ? agent.installUrl : null;

  return (
    <Card className="flex min-w-0 flex-wrap content-between items-center justify-between gap-x-6 gap-y-3 !px-4 !py-3.5">
      <div className="max-w-full min-w-0">
        <div className="flex items-baseline gap-2.5">
          <h3 className="text-[15px] leading-[1.35] font-semibold whitespace-nowrap text-ink">{agent.name}</h3>
          {state !== "ready" && <span className={cx("sz-status", state === "signedOut" && "text-warning")}>{t(`cards.state.${state}`)}</span>}
        </div>
        {state === "ready" && <Account agent={agent} className="mt-1" />}
        {state === "missing" && page && <p className="sz-label mt-1">{t("cards.install_page", { host: new URL(page).host })}</p>}
        {agent.checkError && <p className="mt-1 text-[13px] text-warning">{t("cards.check_error")}</p>}
      </div>

      <div className="flex max-w-full min-w-0 flex-col gap-2">
        {state === "missing" && agent.installCommand && (
          <div className="flex max-w-[380px] min-w-0 items-center gap-1 rounded-[8px] bg-kbd py-0.5 pr-0.5 pl-2.5">
            <code className="min-w-0 flex-1 truncate font-mono text-[12px] text-ink-2" title={agent.installCommand} data-selectable>{agent.installCommand}</code>
            <IconButton label={t("cards.copy_command")} onClick={() => invoke("clipboard_write_text", { text: agent.installCommand }).then(() => notify({ tone: "success", title: t("cards.copied") }), () => {})}>
              <RiFileCopyLine size={16} />
            </IconButton>
          </div>
        )}
        <div className="flex flex-wrap items-center gap-2">
          {state === "ready" && <Button variant={step} size="sm" loading={busy === "connect_agent"} onClick={() => run("connect_agent")}>{t("cards.connect")}</Button>}
          {state === "signedOut" && <Button variant={step} size="sm" loading={busy === "sign_in_agent"} onClick={() => run("sign_in_agent", t("cards.sign_in_opened"))}>{t("cards.sign_in")}</Button>}
          {state === "missing" && <Button variant={step} size="sm" loading={busy === "install_agent"} onClick={() => page ? run("install_agent", t("cards.install_opened_web"), t("cards.web_hint")) : run("install_agent", t("cards.install_opened"))}>{t("cards.install")}</Button>}
          {(state === "signedOut" || state === "missing" || agent.checkError) && (
            <Button variant="ghost" size="sm" loading={busy === "refresh_agents"} onClick={() => run("refresh_agents")}>{t("cards.check_again")}</Button>
          )}
        </div>
      </div>
    </Card>
  );
}

/** A connected agent, in one row: its name, whose account it uses, how much of its plan's limits is used while it
 *  works, and the way out. */
export function AgentRow({ agent, usage, onChanged }: { agent: Agent; usage?: Usage; onChanged: (result: unknown) => void }) {
  const { busy, run, t } = useAgentCommands(agent, onChanged);
  return (
    <li className="flex min-h-11 flex-wrap items-center gap-x-4 gap-y-1 px-4 py-2.5">
      <div className="min-w-[200px] flex-1">
        <h3 className="text-[15px] leading-[1.35] font-semibold text-ink">{agent.name}</h3>
        <Account agent={agent} className="mt-1" />
        {agent.checkError && <p className="text-[13px] text-warning">{t("cards.check_error")}</p>}
      </div>
      {usage && (
        <span className="flex shrink-0 gap-4 text-[13px] text-muted tabular-nums">
          {usage.fiveHour !== undefined && <span>{t("cards.usage_five_hour", { value: Math.round(usage.fiveHour) })}</span>}
          {usage.weekly !== undefined && <span>{t("cards.usage_week", { value: Math.round(usage.weekly) })}</span>}
        </span>
      )}
      <div className="flex shrink-0 items-center gap-1">
        {agent.checkError && <Button variant="ghost" size="sm" loading={busy === "refresh_agents"} onClick={() => run("refresh_agents")}>{t("cards.check_again")}</Button>}
        <Button variant="ghost" size="sm" loading={busy === "disconnect_agent"} onClick={() => run("disconnect_agent")}>{t("cards.disconnect")}</Button>
      </div>
    </li>
  );
}
