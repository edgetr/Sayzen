import { useState } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { useSettings } from "@/lib/settings";
import { Button, Hint, Select, useToast } from "@/ui";
import { PULSE_CHOICES, pulseLabel } from "../settings/Assistant";
import type { AssistantHome } from "./types";

/** How often Sayzen looks on its own, and a way to make it look now. */
export function Pulse({ home }: { home: AssistantHome | undefined }) {
  const { t } = useTranslation("home");
  const { t: ts } = useTranslation("settings");
  const { settings, update } = useSettings();
  const notify = useToast();
  const [asking, setAsking] = useState(false);
  const minutes = settings?.pulse_minutes ?? home?.pulse.minutes ?? 60;
  const looking = home?.running === "pulse";

  const look = async () => {
    setAsking(true);
    try { await invoke("assistant_pulse_now"); } catch (failure) { notify({ tone: "danger", title: t("pulse"), description: errorMessage(failure) }); }
    finally { setAsking(false); }
  };

  return (
    <section>
      <header className="flex min-h-8 items-center">
        <h2 className="sz-title flex items-center gap-0.5">{t("pulse")}<Hint text={t("pulse_note")} /></h2>
      </header>
      <div className="mt-2 flex flex-wrap items-center gap-2">
        <Select aria-label={t("pulse")} className="!w-auto flex-auto" value={String(minutes)} disabled={!settings}
          onChange={event => update({ type: "set_pulse_minutes", minutes: Number(event.target.value) }).catch(failure => notify({ tone: "danger", title: t("pulse"), description: errorMessage(failure) }))}
          options={PULSE_CHOICES.map(value => ({ value: String(value), label: pulseLabel(value, ts) }))} />
        <Button loading={asking || looking} disabled={!(home?.canRunAlone ?? home?.hasKey)} onClick={look}>{t("pulse_now")}</Button>
      </div>
    </section>
  );
}
