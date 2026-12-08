import { RiExternalLinkLine } from "@remixicon/react";
import { useCallback, useEffect, useRef, useState } from "react";
import icon from "@/assets/icon.png";
import { errorMessage, invoke, platform } from "@/lib/bridge";
import { useNative } from "@/lib/useNative";
import { Button, Dialog, Section, SettingRow, Spinner, useConfirm } from "@/ui";
import { Choice, useRun, useT } from "./parts";

const REPOSITORY_URL = "https://github.com/edgetr/Sayzen";

type NoticeDocument = "third_party" | "license" | "notice";
/** Swift: WebCoordinator "get_licence_notice" (LicenceNotices.read). */
type LicenceNotice = { document: NoticeDocument; filename: string; text: string };
const NOTICE_DOCUMENTS: readonly NoticeDocument[] = ["third_party", "license", "notice"];

function NoticesDialog({ open, onClose }: { open: boolean; onClose: () => void }) {
  const { t } = useT();
  const [document, setDocument] = useState<NoticeDocument>("third_party");
  const [texts, setTexts] = useState<Partial<Record<NoticeDocument, string>>>({});
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const scrollBox = useRef<HTMLDivElement>(null);
  const request = useRef(0);

  const load = useCallback(async (target: NoticeDocument) => {
    const id = ++request.current;
    setLoading(true);
    setError(null);
    try {
      const result = await invoke<LicenceNotice>("get_licence_notice", { document: target });
      if (request.current !== id) return;
      setTexts(previous => ({ ...previous, [target]: result.text }));
      setLoading(false);
    } catch (caught) {
      if (request.current !== id) return;
      setError(errorMessage(caught));
      setLoading(false);
    }
  }, []);

  const currentText = texts[document];
  useEffect(() => {
    if (!open) { request.current++; return; }
    if (currentText === undefined) load(document);
  }, [open, document, currentText, load]);

  useEffect(() => {
    if (open) scrollBox.current?.scrollTo({ top: 0 });
  }, [open, document]);

  return (
    <Dialog
      open={open}
      onClose={onClose}
      title={t("about.acknowledgements")}
      width={680}
      actions={<Button onClick={onClose}>{t("about.close")}</Button>}
    >
      <div className="mb-3">
        <Choice
          value={document}
          onChange={setDocument}
          label={t("about.documents.label")}
          options={NOTICE_DOCUMENTS.map(value => ({ value, label: t(`about.documents.${value}`) }))}
        />
      </div>
      <div
        ref={scrollBox}
        className="h-[52vh] max-h-[520px] min-h-[260px] overflow-y-auto rounded-[10px] border border-line bg-surface p-4"
      >
        {currentText !== undefined ? (
          <pre data-selectable className="m-0 font-mono text-[12px] leading-[1.55] break-words whitespace-pre-wrap text-ink-2">
            {currentText}
          </pre>
        ) : loading ? (
          <div className="flex h-full items-center justify-center text-muted">
            <Spinner size={18} />
          </div>
        ) : (
          <div className="flex h-full flex-col items-center justify-center gap-3 px-4 text-center">
            <p className="text-[13.5px] text-muted">{error || t("about.document_load_failed")}</p>
            <Button size="sm" onClick={() => load(document)}>{t("common.retry")}</Button>
          </div>
        )}
      </div>
    </Dialog>
  );
}

export default function About() {
  const { t } = useT();
  const run = useRun();
  const { data: version } = useNative<string>("app_version");
  const [restarting, setRestarting] = useState(false);
  const [noticesOpen, setNoticesOpen] = useState(false);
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
          <div className="sz-label mt-0.5" data-selectable>{version ? t("about.version", { version }) : "\u00a0"}</div>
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
      <Section title={t("about.licences")}>
        <SettingRow
          title={t("about.open_source")}
          description={t("about.open_source_note")}
          control={
            <Button
              size="sm"
              icon={<RiExternalLinkLine size={15} />}
              className="flex-row-reverse"
              onClick={() => invoke("open_external", { url: REPOSITORY_URL }).catch(() => {})}
            >
              {t("about.source_button")}
            </Button>
          }
        />
        {platform() !== "windows" && (
          <SettingRow
            title={t("about.acknowledgements")}
            description={t("about.acknowledgements_note")}
            control={<Button size="sm" onClick={() => setNoticesOpen(true)}>{t("about.acknowledgements_button")}</Button>}
          />
        )}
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
      <NoticesDialog open={noticesOpen} onClose={() => setNoticesOpen(false)} />
    </>
  );
}
