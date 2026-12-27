import { useActionFocus } from "@/lib/useActionFocus";
import { invoke } from "@/lib/bridge";
import { useShared, type AccountStatus } from "@/lib/shared";
import { Button, LoadError, Section, SettingRow, Spinner } from "@/ui";
import { Status, useBusy, useRun, useT } from "./parts";

/** Settings › Account: optional, and only for sharing notes. Signing in opens the browser (WebCoordinator+Account.swift);
 *  signing out keeps every note on this Mac. */
export default function Account() {
  const { t } = useT();
  const run = useRun();
  const [busy, during] = useBusy();
  const { account, state, retryAccount } = useShared();
  const { action, remember } = useActionFocus(!!account?.signing_in || !!busy);
  const act = (command: string) => {
    remember();
    return during(command, () => run(() => invoke<AccountStatus>(command)));
  };

  return (
    <>
      {retryAccount ? <div role="alert" className="mb-6"><LoadError error={{ message: t("account.unavailable") }} onRetry={retryAccount} /></div>
        : !account ? <div className="flex h-24 items-center justify-center text-muted"><Spinner size={18} /></div>
        : !account.configured ? <p className="mb-8 text-[14px] text-muted">{t("account.not_configured")}</p>
        : (
          <Section>
            {account.signed_in ? (
              <SettingRow
                title={account.email ? t("account.signed_in_as", { email: account.email }) : t("account.signed_in")}
                hint={t("account.sign_out_note")}
                description={state === "failed" ? t("account.server_refused") : undefined}
                control={<>
                  {state === "connecting" && <Status tone="plain">{t("account.connecting")}</Status>}
                  <Button ref={action} loading={busy === "account_sign_out"} onClick={() => act("account_sign_out")}>{t("account.sign_out")}</Button>
                </>}
              />
            ) : (
              <SettingRow
                title={account.expired ? t("account.expired") : t("account.signed_out")}
                description={t("account.sign_in_note")}
                control={account.signing_in ? <>
                  <Status tone="plain">{t("account.signing_in")}</Status>
                  <Button ref={action} variant="ghost" onClick={() => act("account_cancel_sign_in")}>{t("account.cancel")}</Button>
                </> : <Button ref={action} variant="primary" loading={busy === "account_sign_in"} onClick={() => act("account_sign_in")}>{t(account.expired ? "account.sign_in_again" : "account.sign_in")}</Button>}
              />
            )}
          </Section>
        )}
      <div className="space-y-2 px-1 text-[13px] text-muted">
        <h2 className="sz-title">{t("account.what")}</h2>
        <p>{t("account.keeps")}</p>
        <p>{t("account.what_not")}</p>
        {account?.configured && <p>{t("account.test_service")}</p>}
      </div>
    </>
  );
}
