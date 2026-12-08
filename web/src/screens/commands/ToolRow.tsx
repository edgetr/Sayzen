import { useTranslation } from "react-i18next";
import { Select, Toggle, cx } from "@/ui";
import { policies, type Policy, type Tool } from "./types";

/** One tool: its name (what it does shows on hover), when it may run (ask first, always, never) and whether it is offered at all. */
export function ToolRow({ tool, policy, disabled, onPolicy, onEnabled, className }: {
  tool: Tool; policy: Policy; disabled?: boolean; onPolicy: (policy: Policy) => void; onEnabled: (enabled: boolean) => void; className?: string;
}) {
  const { t } = useTranslation("commands");
  const name = tool.title || tool.name;
  const off = !tool.enabled || policy === "deny";
  return (
    <div className={cx("flex items-center gap-4 px-5 py-3.5", className)}>
      <div className="min-w-0 flex-1">
        <div className={cx("truncate text-[14px] font-medium", off ? "text-muted" : "text-ink")} title={tool.description || undefined}>{name}</div>
      </div>
      <Select
        aria-label={t("tools.policy_for", { name })}
        className="!w-[148px]"
        value={policy}
        disabled={disabled || !tool.enabled}
        onChange={event => onPolicy(event.target.value as Policy)}
        options={policies.map(value => ({ value, label: t(`tools.policy.${value}`) }))}
      />
      <Toggle label={t("tools.enabled_for", { name })} checked={tool.enabled} disabled={disabled || !tool.user_toggleable} onChange={onEnabled} />
    </div>
  );
}

export const policyOf = (value: string | undefined): Policy => (value === "auto" || value === "deny" ? value : "ask");
