import { RiAddLine } from "@remixicon/react";
import { useCallback, useEffect, useState } from "react";
import { useTranslation } from "react-i18next";
import { useNavigation } from "@/app/navigation";
import { Button, PageHeader, Tabs, useSwitchEntrance } from "@/ui";
import { Guide } from "./Guide";
import { Presets } from "./Presets";

const views = ["ask", "presets"] as const;
type View = (typeof views)[number];
const viewOf = (section?: string): View => (views as readonly string[]).includes(section ?? "") ? section as View : "ask";

export default function Commands() {
  const { t } = useTranslation("commands");
  const { section, go } = useNavigation();
  const [view, setView] = useState<View>(() => viewOf(section));
  // The tools live with the connections now: an older request for "commands/tools" leads there.
  useEffect(() => { if (section === "tools") go("settings", "connections"); else if (section) setView(viewOf(section)); }, [section, go]);
  const entrance = useSwitchEntrance(view, views);
  const [creating, setCreating] = useState(false);
  const created = useCallback(() => setCreating(false), []);

  return (
    <div>
      <PageHeader label={t("label")} title={t("title")}
        actions={view === "presets" && <Button variant="primary" icon={<RiAddLine size={18} />} onClick={() => setCreating(true)}>{t("presets.new")}</Button>} />
      <Tabs<View> value={view} onChange={setView} className="mb-8" options={views.map(value => ({ value, label: t(`tabs.${value}`) }))} />
      <div role="tabpanel" aria-label={t(`tabs.${view}`)} key={view} {...entrance}>
        {view === "ask" && <Guide />}
        {view === "presets" && <Presets creating={creating} onCreating={created} />}
      </div>
    </div>
  );
}
