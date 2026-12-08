import { useTranslation } from "react-i18next";
import { Button } from "./Button";
import { Callout } from "./Layout";

/** A screen's first load failed: what the engine said, and a way to ask again. */
export function LoadError({ error, onRetry }: { error: { message: string }; onRetry: () => void }) {
  const { t } = useTranslation("app");
  return <Callout tone="danger" title={t("errors.load")} action={<Button size="sm" onClick={onRetry}>{t("actions.retry")}</Button>}>{error.message}</Callout>;
}
