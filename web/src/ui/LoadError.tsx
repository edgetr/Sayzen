import { useEffect, useRef } from "react";
import { useTranslation } from "react-i18next";
import { Button } from "./Button";
import { Callout } from "./Layout";

/** A screen's first load failed: what the engine said, and a way to ask again. */
export function LoadError({ error, onRetry }: { error: { message: string }; onRetry: () => void }) {
  const { t } = useTranslation("app");
  // A second failure leaves Try again in place. On success the button disappears.
  // Remember this page only, so a late result cannot focus a different screen.
  const page = useRef<Element | null>(null);
  useEffect(() => () => {
    if (page.current?.isConnected && document.activeElement === document.body) {
      page.current.querySelector<HTMLElement>("h1[tabindex]")?.focus();
    }
  }, []);
  const retry = <Button size="sm" onClick={event => {
    const button = event.currentTarget;
    page.current = document.activeElement === button ? button.closest("[data-screen]") : null;
    onRetry();
  }}>{t("actions.retry")}</Button>;
  return <Callout tone="danger" title={t("errors.load")} action={retry}>{error.message}</Callout>;
}
