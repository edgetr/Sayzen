// The person's glass settings on every page: System Settings › Appearance › Liquid Glass (clear to tinted),
// Reduce Transparency and Increase Contrast. Native reads them (Sources/Sayzen/SystemGlass.swift) and sends the
// look the pages' own glass should have; this paints it onto <html> as CSS variables that styles/accent.css uses.

/** SystemGlass.payload in Swift. */
export type GlassLook = {
  solid: boolean;
  contrast: boolean;
  tint: number;
  fill: number;
  panel: number;
  wash: number;
  blur: number;
  saturate: number;
  rim: number;
};

const unit = (value: unknown, fallback: number, max = 1) =>
  typeof value === "number" && Number.isFinite(value) ? Math.min(max, Math.max(0, value)) : fallback;

/** A look from native, with anything missing or malformed at the clear end of the slider. */
export function normalizeGlassLook(value: unknown): GlassLook {
  const source = (value && typeof value === "object" ? value : {}) as Record<string, unknown>;
  return {
    solid: source.solid === true,
    contrast: source.contrast === true,
    tint: unit(source.tint, 0),
    fill: unit(source.fill, 0.42),
    panel: unit(source.panel, 0.8),
    wash: unit(source.wash, 0.1),
    blur: unit(source.blur, 12, 60),
    saturate: unit(source.saturate, 1.9, 3),
    rim: unit(source.rim, 1),
  };
}

const percent = (value: number) => `${Math.round(value * 1000) / 10}%`;

/** Paints a look onto the page. Returns false when nothing changed. */
export function applyGlassLook(value: unknown, root: HTMLElement = document.documentElement): boolean {
  const look = normalizeGlassLook(value);
  const vars: Record<string, string> = {
    "--sz-glass-fill": percent(look.fill),
    "--sz-glass-panel": percent(look.panel),
    "--sz-glass-wash": percent(look.wash),
    "--sz-glass-blur": `${look.blur}px`,
    "--sz-glass-saturate": String(look.saturate),
    "--sz-glass-rim": String(look.rim),
  };
  const transparency = look.solid ? "reduced" : "full";
  const contrast = look.contrast ? "more" : "normal";
  const changed = root.dataset.transparency !== transparency || root.dataset.contrast !== contrast
    || Object.entries(vars).some(([name, css]) => root.style.getPropertyValue(name) !== css);
  if (!changed) return false;
  for (const [name, css] of Object.entries(vars)) root.style.setProperty(name, css);
  root.dataset.transparency = transparency;
  root.dataset.contrast = contrast;
  return true;
}
