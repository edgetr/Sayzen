import { useState } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { useSettings } from "@/lib/settings";
import { Button, Select, useToast } from "@/ui";
import { PULSE_CHOICES, pulseLabel } from "../settings/Assistant";
import { relative, type AssistantHome } from "./types";

/** How often Sayzen looks on its own, when it looks next, and a way to make it look now. */
export function Pulse({ home, now }: { home: AssistantHome | undefined; now: number }) {
  const { t, i18n } = useTranslation("home");
  const { t: ts } = useTranslation("settings");
  const { settings, update } = useSettings();
  const notify = useToast();
  const [asking, setAsking] = useState(false);
  const minutes = settings?.pulse_minutes ?? home?.pulse.minutes ?? 60;
  const looking = home?.running === "pulse";
  const nextAt = home?.pulse.nextAt ? new Date(home.pulse.nextAt).getTime() : null;
  const lastAt = home?.pulse.lastAt ? new Date(home.pulse.lastAt).getTime() : null;
  const when = looking ? t("doing.pulse") : minutes && nextAt ? t("next_pulse", { when: relative(Math.max(nextAt, now), i18n.language, now) })
    : lastAt ? t("pulse_last", { when: relative(lastAt, i18n.language, now) }) : "";

  const look = async () => {
    setAsking(true);
    try { await invoke("assistant_pulse_now"); } catch (failure) { notify({ tone: "danger", title: t("pulse"), description: errorMessage(failure) }); }
    finally { setAsking(false); }
  };

  return (
    <section>
      <header className="flex min-h-[34px] items-center justify-between border-b border-line pb-2.5">
        <h2 className="sz-title">{t("pulse")}</h2>
        <Select aria-label={t("pulse")} className="!h-8 !w-[176px] !text-[13px]" value={String(minutes)} disabled={!settings}
          onChange={event => update({ type: "set_pulse_minutes", minutes: Number(event.target.value) }).catch(failure => notify({ tone: "danger", title: t("pulse"), description: errorMessage(failure) }))}
          options={PULSE_CHOICES.map(value => ({ value: String(value), label: pulseLabel(value, ts) }))} />
      </header>
      <p className="mt-3 text-[13px] leading-relaxed text-muted">{t("pulse_note")}</p>
      <div className="mt-3 flex items-center justify-between gap-3">
        <span className={looking ? "sz-label sz-shimmer" : "sz-label"}>{when}</span>
        <Button size="sm" variant="ghost" loading={asking} disabled={looking || !(home?.canRunAlone ?? home?.hasKey)} onClick={look}>{t("pulse_now")}</Button>
      </div>
    </section>
  );
}
