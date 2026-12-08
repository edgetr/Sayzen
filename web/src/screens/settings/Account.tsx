import { invoke } from "@/lib/bridge";
import { useShared, type AccountStatus } from "@/lib/shared";
import { Button, Section, SettingRow, Spinner } from "@/ui";
import { Status, useBusy, useRun, useT } from "./parts";

/** Settings › Account: optional, and only for sharing notes. Signing in opens the browser (WebCoordinator+Account.swift);
 *  signing out keeps every note on this Mac. */
export default function Account() {
  const { t } = useT();
  const run = useRun();
  const [busy, during] = useBusy();
  const { account, state } = useShared();
  const act = (command: string) => during(command, () => run(() => invoke<AccountStatus>(command)));

  return (
    <>
      {!account ? <div className="flex h-24 items-center justify-center text-muted"><Spinner size={18} /></div>
        : !account.configured ? <p className="mb-8 max-w-[60ch] text-[14px] text-muted">{t("account.not_configured")}</p>
        : (
          <Section title={t("account.sign_in_title")}>
            {account.signed_in ? (
              <SettingRow
                title={account.email ? t("account.signed_in_as", { email: account.email }) : t("account.signed_in")}
                description={state === "failed" ? t("account.server_refused") : t("account.sign_out_note")}
                control={<>
                  {state === "connecting" && <Status tone="plain">{t("account.connecting")}</Status>}
                  {state === "ready" && <Status tone="success">{t("account.connected")}</Status>}
                  <Button loading={busy === "account_sign_out"} onClick={() => act("account_sign_out")}>{t("account.sign_out")}</Button>
                </>}
              />
            ) : (
              <SettingRow
                title={account.expired ? t("account.expired") : t("account.signed_out")}
                description={t("account.sign_in_note")}
                control={account.signing_in ? <>
                  <Status tone="plain">{t("account.signing_in")}</Status>
                  <Button variant="ghost" onClick={() => act("account_cancel_sign_in")}>{t("account.cancel")}</Button>
                </> : <Button variant="primary" loading={busy === "account_sign_in"} onClick={() => act("account_sign_in")}>{t(account.expired ? "account.sign_in_again" : "account.sign_in")}</Button>}
              />
            )}
          </Section>
        )}
      <Section title={t("account.what")} description={t("account.what_not")}>
        <SettingRow title={t("account.keeps.who")} description={t("account.keeps.who_note")} />
        <SettingRow title={t("account.keeps.notes")} description={t("account.keeps.notes_note")} />
        <SettingRow title={t("account.keeps.meetings")} description={t("account.keeps.meetings_note")} />
      </Section>
      {account?.configured && <p className="max-w-[60ch] px-1 text-[13px] text-muted">{t("account.test_service")}</p>}
    </>
  );
}
