import { useTranslation } from "react-i18next";

/** Fades in only after 300 ms, so anything that loads faster never flashes it. */
export function Spinner({ size = 16 }: { size?: number }) {
  const { t } = useTranslation("app");
  return (
    <span
      role="status"
      aria-label={t("loading")}
      className="inline-block shrink-0 rounded-full border-2 border-current border-t-transparent opacity-70"
      style={{ width: size, height: size, animation: "sz-spin 800ms linear infinite, sz-fade 200ms ease-out 300ms backwards" }}
    />
  );
}
