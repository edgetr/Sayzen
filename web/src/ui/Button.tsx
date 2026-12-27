import type { ButtonHTMLAttributes, ComponentPropsWithRef, ReactNode } from "react";
import { cx } from "./cx";
import { Spinner } from "./Spinner";

type Variant = "primary" | "secondary" | "ghost" | "danger" | "destructive";
type Size = "sm" | "md";

// Native-feeling controls: one solid accent for the main action, quiet raised or bare buttons for the rest, a red
// outline or fill for what can't be undone. No gradients, no grain.
const variants: Record<Variant, string> = {
  primary: "bg-accent text-on-accent shadow-[0_1px_1px_rgb(0_0_0/8%)] enabled:hover:opacity-90",
  secondary: "border border-line-strong bg-raised text-ink shadow-[0_1px_1px_rgb(0_0_0/4%)] enabled:hover:bg-tint",
  ghost: "text-ink-2 enabled:hover:bg-tint enabled:hover:text-ink",
  danger: "border border-danger/30 text-danger enabled:hover:bg-danger-tint",
  /** The confirming button of a delete or other change that can't be undone. */
  destructive: "bg-danger text-page enabled:hover:brightness-[1.08]",
};
const sizes: Record<Size, string> = {
  sm: "h-8 gap-1.5 rounded-[8px] px-3 text-[13px]",
  md: "h-9 gap-2 rounded-[8px] px-4 text-[13.5px]",
};

type ButtonProps = ComponentPropsWithRef<"button"> & { variant?: Variant; size?: Size; icon?: ReactNode; loading?: boolean };

export function Button({ variant = "secondary", size = "md", icon, loading, disabled, className, children, type = "button", ...props }: ButtonProps) {
  const spinner = <Spinner size={size === "sm" ? 14 : 16} />;
  // The spinner takes the icon's place. A button without an icon keeps its label's width while the spinner sits
  // over it, so it doesn't grow and push its neighbours the moment it is pressed.
  const covered = loading && !icon && children != null;
  return (
    <button
      type={type}
      disabled={disabled || loading}
      aria-busy={loading || undefined}
      className={cx(
        "inline-flex shrink-0 items-center justify-center font-medium whitespace-nowrap transition-[filter,background-color,color,transform] duration-150 ease-out-soft enabled:active:scale-[0.98] disabled:cursor-not-allowed disabled:opacity-50",
        variants[variant], sizes[size], covered && "relative", className,
      )}
      {...props}
    >
      {covered ? <>
        <span className="invisible">{children}</span>
        <span className="absolute inset-0 flex items-center justify-center">{spinner}</span>
      </> : <>
        {loading ? spinner : icon}
        {children}
      </>}
    </button>
  );
}

export function IconButton({ label, className, children, type = "button", ...props }: ButtonHTMLAttributes<HTMLButtonElement> & { label: string }) {
  return (
    <button
      type={type}
      aria-label={label}
      title={label}
      className={cx("inline-flex size-8 shrink-0 items-center justify-center rounded-[8px] text-muted transition-colors duration-150 enabled:hover:bg-tint enabled:hover:text-ink disabled:opacity-40", className)}
      {...props}
    >
      {children}
    </button>
  );
}
