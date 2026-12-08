// Optional: what can come along from before Sayzen. The words and snippets of a Wispr Flow profile on this Mac
// (shown only when there is one), and the coding agents Sayzen can hand tasks to. Both are also on the Dictionary and
// Agents screens; nothing here is needed to use Sayzen.
import { useState } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { useNative } from "@/lib/useNative";
import { Button, Callout, Card } from "@/ui";
import type { Term } from "@/screens/dictionary";
import { WisprImport } from "@/screens/dictionary/WisprImport";
import type { Agent } from "@/screens/agents/types";
import { StepFooter, StepFrame } from "./parts";
import type { StepProps } from "./index";

export function ExtrasStep({ next, back }: StepProps) {
  const { t } = useTranslation("onboarding");
  const { data: wispr } = useNative<{ available: boolean }>("check_wisprflow_available");
  const { data: terms, reload: reloadTerms } = useNative<Term[]>("get_dictionary");
  const { data: agents, setData: setAgents } = useNative<Agent[]>("get_agents", {}, ["agents-changed"]);
  const [importing, setImporting] = useState(false);
  const [imported, setImported] = useState(false);
  const [connecting, setConnecting] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);

  const connect = (agent: Agent) => {
    setConnecting(agent.id); setError(null);
    invoke<Agent>("connect_agent", { agent: agent.id })
      .then(row => setAgents(list => list?.map(item => (item.id === row.id ? { ...item, ...row } : item))), failure => setError(errorMessage(failure)))
      .finally(() => setConnecting(null));
  };
  const state = (agent: Agent) => agent.connected ? "connected" : agent.status === "ready" ? "ready" : agent.status === "missing" ? "missing" : "signed_out";

  return (
    <StepFrame title={t("extras.title")} description={t("extras.description")}
      footer={<StepFooter onBack={back}><Button variant="primary" onClick={next}>{t("continue")}</Button></StepFooter>}>
      {wispr?.available && (
        <Card className="flex items-center justify-between gap-6 !p-6">
          <div>
            <h2 className="text-[15px] font-medium text-ink">{t("extras.wispr_title")}</h2>
            <p className="mt-1 text-[13px] text-muted">{imported ? t("extras.wispr_done") : t("extras.wispr_body")}</p>
          </div>
          <Button onClick={() => setImporting(true)}>{t("extras.wispr_choose")}</Button>
        </Card>
      )}
      <Card className="!p-6">
        <h2 className="text-[15px] font-medium text-ink">{t("extras.agents_title")}</h2>
        <p className="mt-1 text-[13px] text-muted">{t("extras.agents_body")}</p>
        <ul className="mt-4 border-t border-line">
          {(agents ?? []).map(agent => {
            const current = state(agent);
            return (
              <li key={agent.id} className="flex min-h-[52px] items-center justify-between gap-4 border-b border-line py-2 last:border-b-0 last:pb-0">
                <span className="text-[14px] text-ink">{agent.name}</span>
                {current === "ready"
                  ? <Button size="sm" loading={connecting === agent.id} onClick={() => connect(agent)}>{t("extras.connect")}</Button>
                  : <span className={current === "connected" ? "sz-status text-success" : "sz-label"}>{t(`extras.agent_${current}`)}</span>}
              </li>
            );
          })}
        </ul>
      </Card>
      {error && <Callout tone="danger">{error}</Callout>}
      <WisprImport open={importing} onClose={() => setImporting(false)} terms={terms ?? []} onImported={() => { setImported(true); reloadTerms(); }} />
    </StepFrame>
  );
}
