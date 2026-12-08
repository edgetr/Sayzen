import { useState } from "react";
import icon from "@/assets/icon.png";
import { invoke } from "@/lib/bridge";
import { useNative } from "@/lib/useNative";
import { Button, Dialog, Section, SettingRow, useConfirm } from "@/ui";
import { useRun, useT } from "./parts";

export default function About() {
  const { t } = useT();
  const run = useRun();
  const { data: version } = useNative<string>("app_version");
  const [restarting, setRestarting] = useState(false);
  const confirm = useConfirm();
  const showOnboarding = () => confirm({
    title: t("about.onboarding_confirm_title"),
    description: t("about.onboarding_confirm_description"),
    confirm: t("about.onboarding_button"),
    onConfirm: () => run(() => { localStorage.removeItem("sayzen:onboarding-step"); return invoke("reset_onboarding"); }),
  });
  return (
    <>
      <section className="mb-8 flex items-center gap-4 rounded-[12px] border border-line bg-raised px-5 py-4">
        <img src={icon} alt="" className="size-12 rounded-[10px]" draggable={false} />
        <div>
          <div className="text-[18px] leading-[1.25] font-semibold tracking-[-0.01em] text-ink">Sayzen</div>
          <div className="sz-label mt-0.5" data-selectable>{version ? t("about.version", { version }) : " "}</div>
        </div>
      </section>
      <Section title={t("about.app")}>
        <SettingRow
          title={t("about.updates")}
          control={<Button size="sm" onClick={() => run(() => invoke("check_for_updates_now"))}>{t("about.updates_button")}</Button>}
        />
        <SettingRow
          title={t("about.restart")}
          control={<Button size="sm" onClick={() => setRestarting(true)}>{t("about.restart_button")}</Button>}
        />
        <SettingRow
          title={t("about.onboarding")}
          control={<Button size="sm" onClick={showOnboarding}>{t("about.onboarding_button")}</Button>}
        />
      </Section>
      <Dialog
        open={restarting}
        onClose={() => setRestarting(false)}
        title={t("about.restart_title")}
        actions={<>
          <Button onClick={() => setRestarting(false)}>{t("common.cancel")}</Button>
          <Button variant="primary" onClick={() => { setRestarting(false); run(() => invoke("app_restart")); }}>{t("about.restart_button")}</Button>
        </>}
      />
    </>
  );
}
