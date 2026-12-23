// Optional: what can come along from before Sayzen. The words and snippets of a Wispr Flow profile on this Mac
// (shown only when there is one), and the coding agents Sayzen can hand tasks to. Both are also on the Dictionary and
// Agents screens; nothing here is needed to use Sayzen.
import { useState } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { useNative } from "@/lib/useNative";
import { Button, Callout, Section, SettingRow } from "@/ui";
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
    <StepFrame title={t("extras.title")}
      footer={<StepFooter onBack={back}><Button variant="primary" onClick={next}>{t("continue")}</Button></StepFooter>}>
      {wispr?.available && (
        <Section className="!mb-0">
          <SettingRow title={t("extras.wispr_title")}
            control={<Button size="sm" onClick={() => setImporting(true)}>{t(imported ? "extras.wispr_more" : "extras.wispr_import")}</Button>} />
        </Section>
      )}
      {!!agents?.length && (
        <Section title={t("extras.agents_title")} hint={t("extras.agents_body")} className="!mb-0">
          {agents.map(agent => {
            const current = state(agent);
            return (
              <SettingRow key={agent.id} title={agent.name} control={current === "ready"
                ? <Button size="sm" loading={connecting === agent.id} onClick={() => connect(agent)}>{t("extras.connect")}</Button>
                : <span className="text-[13px] text-muted">{t(`extras.agent_${current}`)}</span>} />
            );
          })}
        </Section>
      )}
      {error && <Callout tone="danger">{error}</Callout>}
      <WisprImport open={importing} onClose={() => setImporting(false)} terms={terms ?? []} onImported={() => { setImported(true); reloadTerms(); }} />
    </StepFrame>
  );
}
