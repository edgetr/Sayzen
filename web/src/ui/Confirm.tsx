import { createContext, useCallback, useContext, useState, type ReactNode } from "react";
import { useTranslation } from "react-i18next";
import { Button } from "./Button";
import { Dialog } from "./Dialog";

/** What to ask before a delete or another change that can't be undone. */
type ConfirmRequest = {
  title: ReactNode;
  /** One line on what happens. */
  description?: ReactNode;
  /** The confirming button's words, e.g. "Delete". */
  confirm: ReactNode;
  /** Runs once confirmed. The dialog stays open, showing progress, until it settles; a failure keeps it open. */
  onConfirm: () => Promise<unknown> | unknown;
};

/** Asks before something is removed or changed for good: Cancel (focused first) and a danger-styled confirm. */
export function ConfirmDialog({ open, title, description, confirm, onConfirm, onClose }: Omit<ConfirmRequest, "onConfirm"> & {
  open: boolean; onConfirm: () => Promise<unknown> | unknown; onClose: () => void;
}) {
  const { t } = useTranslation("app");
  const [busy, setBusy] = useState(false);
  const run = async () => {
    setBusy(true);
    try { await onConfirm(); onClose(); } catch { /* the caller reports it */ } finally { setBusy(false); }
  };
  return (
    <Dialog open={open} onClose={onClose} title={title} description={description} width={460}
      actions={<>
        <Button variant="ghost" onClick={onClose}>{t("actions.cancel")}</Button>
        <Button variant="destructive" loading={busy} onClick={run}>{confirm}</Button>
      </>}
    />
  );
}

const ConfirmContext = createContext<(request: ConfirmRequest) => void>(() => {});

/** Holds the one confirmation dialog the window shows; `useConfirm()` opens it. */
export function ConfirmProvider({ children }: { children: ReactNode }) {
  const [request, setRequest] = useState<ConfirmRequest | null>(null);
  const close = useCallback(() => setRequest(null), []);
  return (
    <ConfirmContext.Provider value={setRequest}>
      {children}
      <ConfirmDialog open={request !== null} onClose={close} title={request?.title ?? ""} description={request?.description}
        confirm={request?.confirm ?? ""} onConfirm={() => request?.onConfirm()} />
    </ConfirmContext.Provider>
  );
}

/** `confirm({ title, description, confirm, onConfirm })` asks first and runs `onConfirm` only when the person agrees. */
export const useConfirm = () => useContext(ConfirmContext);
