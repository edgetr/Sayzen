import { useState } from "react";
import { useTranslation } from "react-i18next";
import { invoke } from "@/lib/bridge";
import { Button } from "@/ui";
import { useRun } from "./parts";

/** Recheck in place. Opening Settings or replacing an old grant is always a separate choice. */
export function AccessHelp({ refresh }: { refresh: () => void }) {
  const { t } = useTranslation("settings");
  const run = useRun();
  const [checked, setChecked] = useState(false);
  const [pending, setPending] = useState(false);
  const check = async () => {
    setPending(true);
    const permissions = await run(() => invoke<{ accessibility: boolean }>("check_permissions"));
    setChecked(permissions?.accessibility === false);
    setPending(false);
    refresh();
  };
  return <details className="text-[13px] leading-5 text-ink-2">
    <summary className="cursor-pointer w-fit">{t("privacy.already")}</summary>
    <p className="mt-2 max-w-prose">{t("privacy.repair")}</p>
    <div className="mt-2 flex items-center gap-3">
      <Button size="sm" loading={pending} onClick={check}>{t("privacy.check")}</Button>
      <span role="status">{checked && t("privacy.still_off")}</span>
    </div>
  </details>;
}
