// What Sayzen couldn't read at launch (AppBackend.storageProblems, sent with get_profile): which saved data, what that
// means until it is fixed, and the fix. Every fix keeps the unreadable file beside the new one (LocalStore.setAside).
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { Button, Callout, useConfirm, useToast } from "@/ui";

export type StorageProblem = { part: "settings" | "history"; files: string[]; cause: "unreadable" | "keychain" };

export function StorageNotice({ problems, onFixed }: { problems: StorageProblem[]; onFixed: () => void }) {
  const { t } = useTranslation("app");
  const confirm = useConfirm();
  const notify = useToast();
  const failed = (error: unknown) => { notify({ tone: "danger", title: t("storage.failed"), description: errorMessage(error) }); throw error; };
  const reveal = (part: string) => invoke("storage_reveal", { part }).catch(error => notify({ tone: "danger", title: t("storage.reveal_failed"), description: errorMessage(error) }));
  const startOver = (problem: StorageProblem) => confirm({
    title: t(`storage.${problem.part}.confirm_title`),
    description: t(`storage.${problem.part}.confirm_description`),
    confirm: t(`storage.${problem.part}.start_over`),
    onConfirm: () => invoke("storage_start_over", { part: problem.part }).then(() => { notify({ tone: "success", title: t(`storage.${problem.part}.fixed`) }); onFixed(); }, failed),
  });
  return (
    <div className="mb-8 flex flex-col gap-3">
      {problems.map(problem => {
        const keychain = problem.cause === "keychain";
        return (
          <Callout key={problem.part} tone="danger" title={t(`storage.${problem.part}.title`)}
            action={
              <div className="flex items-center gap-2">
                {keychain
                  ? <Button size="sm" variant="primary" onClick={() => invoke("app_restart").catch(() => {})}>{t("storage.restart")}</Button>
                  : <Button size="sm" variant="primary" onClick={() => startOver(problem)}>{t(`storage.${problem.part}.start_over`)}</Button>}
                <Button size="sm" onClick={() => reveal(problem.part)}>{t("storage.reveal")}</Button>
              </div>
            }>
            {t(keychain ? `storage.${problem.part}.keychain` : `storage.${problem.part}.body`)}
          </Callout>
        );
      })}
    </div>
  );
}
