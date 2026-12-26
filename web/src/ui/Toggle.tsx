import { cx } from "./cx";

/** A switch. `label` names it for assistive technology when no visible label is attached. */
export function Toggle({ checked, onChange, disabled, label }: { checked: boolean; onChange: (checked: boolean) => void; disabled?: boolean; label: string }) {
  return (
    <button
      type="button"
      role="switch"
      aria-checked={checked}
      aria-label={label}
      disabled={disabled}
      onClick={() => onChange(!checked)}
      className={cx(
        "relative inline-flex h-[22px] w-[38px] shrink-0 items-center rounded-full transition-colors duration-200 ease-out-soft disabled:opacity-50",
        "forced-colors:focus-visible:outline-[Highlight] forced-colors:ring-1 forced-colors:ring-[ButtonText] forced-colors:forced-color-adjust-none forced-colors:bg-[ButtonFace]",
        checked ? "bg-accent" : "bg-[color-mix(in_oklab,var(--color-ink)_50%,transparent)]",
      )}
    >
      <span
        className={cx(
          "absolute top-[2px] left-[2px] size-[18px] rounded-full shadow-[0_1px_2px_rgb(0_0_0/22%),0_0_0_0.5px_rgb(0_0_0/6%)] transition-transform duration-200 ease-out-soft forced-colors:bg-[ButtonText]",
          checked ? "translate-x-4 bg-on-accent" : "translate-x-0 bg-white",
        )}
      />
    </button>
  );
}
